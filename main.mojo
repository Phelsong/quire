from std.time import perf_counter
from std.memory import alloc, Layout, stack_allocation
from std.ffi import external_call
from std.logger import Logger, Level
from std.memory.unsafe_pointer import Pointer

from platform.window import Window, WindowInput
from platform.gamepad import Gamepad
from render.canvas import Canvas

from functions.plex_bridge import (
    PlexSession,
    Config,
    load_config,
    get_servers,
    probe_server,
    get_account_info,
    save_config,
    get_book_detail,
    get_book_tracks,
    download_track,
    get_audio_cache_dir,
)
from functions.ascii import AsciiTable
from resources.config import Config, load_config, save_config, LOG_LEVEL
from resources.keys import KEY_ENTER, KEY_ESCAPE, key_combo

from resources.palette import (
    BG_GRADIENT_BOTTOM,
    BG_GRADIENT_TOP,
    GREEN,
    ERROR_COLOR,
    TEXT_DIM,
)
from resources.plex_objects import LibraryItem, ServerItem, PlexBookCard
from resources.offline_library import (
    from_card,
    save_book_metadata,
    load_saved_books,
    delete_saved_book,
)
from functions.offline_sync import sync_saved_sidecars
from render.imui import UIContext, NavState
from ui import Screen
from ui.font import FontSet
from ui.library_screen import LibraryScreen
from ui.login_screen import LoginScreen
from ui.player_screen import PlayerScreen, OVERLAY_NONE
from ui.selection_screen import SelectionScreen
from ui.settings_screen import SettingsScreen

# ------------------------------------
comptime SCREEN_W = 1200  # Default window width (logical pixels)
comptime SCREEN_H = 1000  # Default window height (logical pixels)


def _eprint(s: String):
    """Unbuffered teardown breadcrumb: crash-safe direct write to fd 2.

    print()/logger go through block-buffered stdout; when a segfault kills
    the process mid-teardown, buffered lines vanish"""
    var mut_s = s
    var addr = Int(mut_s.as_c_string_span().ptr())
    var iov = stack_allocation[2, Int]()
    iov[unsafe_offset=0] = addr  # iov_base
    iov[unsafe_offset=1] = mut_s.byte_length()  # iov_len
    _ = external_call["writev", Int](2, iov, 1)


def main() raises:
    var logger = Logger[LOG_LEVEL]()

    logger.info("opening window")
    # Open a native Wayland window (xdg-shell + wl_shm)
    var win = Window.open("Quire", SCREEN_W, SCREEN_H)
    logger.info("window opened")
    var cur_w = win.frame.width
    var cur_h = win.frame.height

    # Build ASCII lookup table for character input
    var ascii = AsciiTable()
    ascii.init()

    var dpi_for_bake = 1.0  # wl_shm buffer is physical px; scale == 1 for now
    var fonts_box = alloc(Layout[FontSet](count=1)).unsafe_leak()
    fonts_box.unsafe_write(FontSet())
    logger.info("fonts load...")
    fonts_box[unsafe_offset=0].load(
        "assets/CaskaydiaCoveNerdFontMono-Regular.ttf", dpi_for_bake
    )
    logger.info("fonts loaded")

    # Load user font multiplier from config (1.0 = default size)
    var font_multiplier = Float64(1.0)
    var keybinds = Dict[String, List[List[Int]]]()
    var cfg_keybinds = Dict[String, List[String]]()
    try:
        var cfg = load_config()
        font_multiplier = cfg.font_multiplier
        if font_multiplier < 0.5:
            font_multiplier = 0.5
        if font_multiplier > 3.0:
            font_multiplier = 3.0
        # Resolve config keybind specs to keycode combos. Each spec like
        # "KEY_LEFT_SHIFT+KEY_LEFT" becomes [340, 263]. A single key like
        # "KEY_SPACE" becomes [32]. Unknown keys yield an empty combo
        for entry in cfg.keybinds.items():
            var combos = List[List[Int]]()
            for spec in entry.value:
                combos.append(key_combo(spec))
            keybinds[entry.key] = combos^
            cfg_keybinds[entry.key] = entry.value.copy()
    except:
        logger.warning("failed to load config")

    if len(keybinds) == 0:
        var defaults = Config()
        font_multiplier = defaults.font_multiplier
        for entry in defaults.keybinds.items():
            var combos = List[List[Int]]()
            for spec in entry.value:
                combos.append(key_combo(spec))
            keybinds[entry.key] = combos^
            cfg_keybinds[entry.key] = entry.value.copy()

    # Create app state and login screen
    var app_state = PlexSession()
    var screen = Screen()
    var login = LoginScreen(cur_w, cur_h)
    var library = LibraryScreen(cur_w, cur_h)
    var player = PlayerScreen(cur_w, cur_h)
    var selection = SelectionScreen(cur_w, cur_h)
    var settings = SettingsScreen(cur_w, cur_h)
    settings.load_from_config(font_multiplier, cfg_keybinds)
    var was_logged_in = False

    # --- Try to restore saved session ---
    try:
        var saved = load_config()
        var saved_token = saved.account_token
        var saved_server_url = saved.server_url
        var saved_library_id = saved.library_id

        if (
            saved_token.byte_length() > 0
            and saved_server_url.byte_length() > 0
            and saved_library_id.byte_length() > 0
        ):
            # Test if the saved server is still reachable
            var saved_server_token = saved.server_token
            var saved_client_id = saved.client_id
            if saved_client_id.byte_length() == 0:
                saved_client_id = saved.client_identifier
            var test_token = saved_server_token
            if test_token.byte_length() == 0:
                test_token = saved_token

            var test_result = probe_server(
                saved_server_url,
                test_token,
                saved_client_id,
            )
            var server_ok = test_result.ok

            # Restore session from saved config — reachable or not.
            app_state.account_token = saved_token
            app_state.server_token = saved_server_token
            app_state.client_id = saved_client_id
            app_state.server_url = saved_server_url
            app_state.server_name = saved.server_name
            app_state.machine_id = saved.machine_id
            app_state.library_id = saved_library_id
            app_state.library_name = saved.library_name
            app_state.username = saved.username
            app_state.logged_in = True
            if not server_ok:
                app_state.mark_offline()

            screen.current = 1  # Skip to library screen

            var saved_server = ServerItem()
            saved_server.name = app_state.server_name
            saved_server.url = app_state.server_url
            saved_server.token = app_state.server_token
            saved_server.machine_id = app_state.machine_id
            saved_server.is_owned = True
            selection.servers.append(saved_server)
            selection.selected_server_idx = 0
            var saved_library = LibraryItem()
            saved_library.key = app_state.library_id
            saved_library.title = app_state.library_name
            saved_library.lib_type = "artist"
            selection.libraries.append(saved_library)
            selection.selected_library_idx = 0
            selection.phase = 1  # Show library selection phase
            selection.account_token = app_state.account_token
            selection.client_id = app_state.client_id
            selection.status_message = (
                "Selected: "
                + app_state.server_name
                + " / "
                + app_state.library_name
            )
            selection.status_color = GREEN
    except:
        pass  # Config load failure — start fresh with login

    var prev_time = perf_counter()

    var canvas_box = alloc(Layout[Canvas](count=1)).unsafe_leak()
    canvas_box.unsafe_write(
        Canvas(
            win.pixels(), win.frame.width, win.frame.height, win.frame.stride
        )
    )
    var state_box = alloc(Layout[WindowInput](count=1)).unsafe_leak()
    state_box.unsafe_write(win.input.copy())

    # If the user has no pad, open() returns False and the UI treats gamepad binds
    # as inert.
    var pad = Gamepad()
    var pad_ok = pad.open()
    if not pad_ok:
        logger.info("gamepad: no pad found (gamepad binds inert)")
    var pad_box = alloc(Layout[Gamepad](count=1)).unsafe_leak()
    pad_box.unsafe_write(pad^)

    # Spatial navigation
    var nav_box = alloc(Layout[NavState](count=1)).unsafe_leak()
    nav_box.unsafe_write(NavState())

    # Main loop — poll libinput + Wayland events, dispatch, render to the
    # wl_shm buffer, present. The window.poll() close signal exits.
    var frame_n = 0
    var keep_going = True
    while keep_going:
        # Delta time (seconds, monotonic)
        var now = perf_counter()
        var dt = now - prev_time
        prev_time = now

        # Pagination
        if screen.current == 1:
            if library.next_page_requested:
                library.next_page_requested = False
                library.page += 1
                try:
                    library.load_data(app_state)
                except:
                    pass
            elif library.prev_page_requested:
                library.prev_page_requested = False
                if library.page > 0:
                    library.page -= 1
                    try:
                        library.load_data(app_state)
                    except:
                        pass

            # --- One-time sidecar backfill
            if library.sync_requested:
                library.sync_requested = False
                try:
                    var backfilled = sync_saved_sidecars(app_state)
                    library.sync_done = True
                    if backfilled > 0:
                        print(
                            "[Quire] sidecar backfill wrote ",
                            backfilled,
                            " sidecars",
                        )
                        try:
                            library.load_data(app_state)
                        except:
                            pass
                except e:
                    print("[Quire] sidecar backfill failed: " + String(e))

            # Download
            if library.download_requested:
                library.download_requested = False
                var dl_idx = library.download_book_index
                library.download_book_index = -1
                if dl_idx >= 0 and dl_idx < len(library.books):
                    var dl_book = library.books[dl_idx]
                    try:
                        var dl_detail = get_book_detail(
                            app_state.server_url,
                            app_state.server_token,
                            dl_book.rating_key,
                        )
                        var dl_tracks = get_book_tracks(
                            app_state.server_url,
                            app_state.server_token,
                            dl_book.rating_key,
                        )
                        if (
                            len(dl_tracks) > 0
                            and dl_tracks[0].file_key.byte_length() > 0
                        ):
                            var dl_path = download_track(
                                app_state.server_url,
                                app_state.server_token,
                                dl_tracks[0].file_key,
                                dl_book.rating_key,
                                app_state.client_id,
                            )
                            if dl_path.byte_length() > 0:
                                library.status_message = (
                                    "Saved: " + dl_book.title
                                )
                                library.status_color = GREEN
                                library.downloaded_cache[
                                    dl_book.rating_key
                                ] = True
                                try:
                                    var now_ms = Int(
                                        perf_counter()
                                    )  # monotonic; only ordering matters
                                    var meta = from_card(dl_book, now_ms)
                                    save_book_metadata(meta)
                                    library.pinned_books.insert(
                                        0, meta.to_card()
                                    )
                                except e:
                                    print(
                                        "[Quire] sidecar save failed: ",
                                        e,
                                    )
                                try:
                                    library._sort_books_for_display()
                                except:
                                    pass
                            else:
                                library.status_message = (
                                    "Download failed: " + dl_book.title
                                )
                                library.status_color = ERROR_COLOR
                        else:
                            library.status_message = (
                                "No tracks found for: " + dl_book.title
                            )
                            library.status_color = ERROR_COLOR
                    except e:
                        library.status_message = "Download error: " + String(e)
                        library.status_color = ERROR_COLOR

            # Delete saved, non-blocking.
            if library.delete_requested:
                library.delete_requested = False
                var del_idx = library.delete_book_index
                library.delete_book_index = -1
                if del_idx >= 0 and del_idx < len(library.books):
                    var del_book = library.books[del_idx]
                    var removed = delete_saved_book(
                        del_book.rating_key, get_audio_cache_dir()
                    )
                    if removed:
                        library.downloaded_cache[del_book.rating_key] = False
                        var kept = List[PlexBookCard]()
                        for j in range(len(library.pinned_books)):
                            if (
                                library.pinned_books[j].rating_key
                                != del_book.rating_key
                            ):
                                kept.append(library.pinned_books[j])
                        library.pinned_books = kept^
                        library.status_message = "Deleted: " + del_book.title
                        library.status_color = GREEN
                        try:
                            library._sort_books_for_display()
                        except:
                            pass
                    else:
                        library.status_message = (
                            "Nothing saved for: " + del_book.title
                        )
                        library.status_color = ERROR_COLOR

            # Server-side search
            if library.search_query_requested:
                library.search_query_requested = False
                var query = library.pending_search_query
                try:
                    library.run_search(app_state, query)
                except:
                    pass

        if screen.current == 3:
            if selection.libraries_requested:
                selection.libraries_requested = False
                try:
                    selection.load_libraries()
                except:
                    pass

        # Settings screen
        if screen.current == 4:
            if settings.reset_requested:
                settings.reset_requested = False
                var fresh = Config()
                font_multiplier = fresh.font_multiplier
                cfg_keybinds = fresh.keybinds.copy()
                keybinds = Dict[String, List[List[Int]]]()
                for entry in cfg_keybinds.items():
                    var combos = List[List[Int]]()
                    for spec in entry.value:
                        combos.append(key_combo(spec))
                    keybinds[entry.key] = combos^
                settings.load_from_config(font_multiplier, cfg_keybinds)
                settings.status_message = "Reset to defaults"
                settings.status_color = GREEN

            if settings.save_requested:
                settings.save_requested = False
                font_multiplier = settings.font_multiplier
                cfg_keybinds = settings.keybinds.copy()
                # Rebuild resolved combos for UIContext.check_keybind.
                keybinds = Dict[String, List[List[Int]]]()
                for entry in cfg_keybinds.items():
                    var combos = List[List[Int]]()
                    for spec in entry.value:
                        combos.append(key_combo(spec))
                    keybinds[entry.key] = combos^
                try:
                    var cfg = load_config().copy()
                    cfg.font_multiplier = font_multiplier
                    cfg.keybinds = cfg_keybinds.copy()
                    save_config(cfg)
                    settings.dirty = False
                    settings.status_message = "Saved"
                    settings.status_color = GREEN
                except:
                    settings.status_message = "Save failed"
                    settings.status_color = ERROR_COLOR

        # back
        var back_now = win.input.frame_key_pressed(KEY_ESCAPE)
        if (
            not back_now
            and win.input.focused
            and pad_ok
            and pad_box[unsafe_offset=0].was_pressed(6)
        ):
            back_now = True  # gamepad B face button
        if back_now:
            if screen.current == 3:
                if selection.phase == 1:
                    selection.phase = 0
                    selection.selected_library_idx = -1
                    selection.libraries = List[LibraryItem]()
                    selection.scroll_offset = 0.0
                    selection.status_message = "Select a server"
                    selection.status_color = TEXT_DIM
                else:
                    screen.current = 0
            elif screen.current == 2:
                player.stop_and_unload_stream()
                screen.current = 1
            elif screen.current == 4:
                # Settings → Library
                screen.current = 1

        # --- Auth complete → Selection screen transition ---
        if login.auth_complete and screen.current == 0:
            screen.current = 3  # SelectionScreen
            var fetch_ok = False
            var servers = List[ServerItem]()
            try:
                var fetched = get_servers(
                    app_state.account_token,
                    app_state.client_id,
                )
                servers = fetched^
                fetch_ok = True
            except e:
                selection.status_message = String(e)
                selection.status_color = ERROR_COLOR

            if fetch_ok:
                var server_count = len(servers)

                # Guard: no servers found
                if server_count == 0:
                    selection.status_message = "No Plex servers found"
                    selection.status_color = ERROR_COLOR
                else:
                    try:
                        selection.load_servers(
                            servers,
                            app_state.account_token,
                            app_state.client_id,
                        )
                    except e:
                        selection.status_message = String(e)
                        selection.status_color = ERROR_COLOR
            login.auth_complete = False

        # --- Selection complete → Library screen transition ---
        if selection.selection_complete and screen.current == 3:
            # Populate app_state from selected server and library
            var server = selection.servers[selection.selected_server_idx]
            var library_item = selection.libraries[
                selection.selected_library_idx
            ]

            app_state.server_token = server.token
            app_state.server_url = server.url
            app_state.server_name = server.name
            app_state.machine_id = server.machine_id
            app_state.library_id = library_item.key
            app_state.library_name = library_item.title

            # Try to get username from Plex account, fall back to "User"
            var username = "User"
            try:
                var account_info = get_account_info(
                    app_state.account_token,
                    app_state.client_id,
                )
                if account_info.username.byte_length() > 0:
                    username = account_info.username
            except:
                pass  # Non-critical — default to "User"
            app_state.username = username

            app_state.logged_in = True

            # Save config (best-effort — non-critical if it fails)
            try:
                var cfg = Config()
                cfg.account_token = app_state.account_token
                cfg.server_token = server.token
                cfg.client_id = app_state.client_id
                cfg.server_url = server.url
                cfg.server_name = server.name
                cfg.machine_id = server.machine_id
                cfg.library_id = library_item.key
                cfg.library_name = library_item.title
                cfg.username = username
                cfg.client_identifier = app_state.client_id
                save_config(cfg)
            except:
                pass  # Config save failure is non-critical

            selection.selection_complete = False

        # --- Login transition (logged_in flag set by selection flow) ---
        if app_state.logged_in and not was_logged_in:
            # Just logged in — load library data and switch screens
            try:
                library.load_data(app_state)
            except e:
                pass  # Error already stored in library.status_message
            screen.current = 1
            was_logged_in = True
        elif not app_state.logged_in:
            was_logged_in = False

        # --- Play request transition (library -> player) ---
        if library.play_requested and screen.current == 2:
            var book_idx = library.play_book_index
            if book_idx >= 0 and book_idx < len(library.books):
                try:
                    player.load_book(library.books[book_idx], app_state)
                except e:
                    pass  # Proceed with basic card data
            library.play_requested = False
            library.play_book_index = -1

        # --- Rendering ---
        state_box.unsafe_write(win.input.copy())

        # Double-buffering: present() swaps frame/back roles when it commits.
        # The mmap addresses travel WITH the Frame structs, so after a swap
        # the drawing buffer changed — refresh the Canvas box to the current
        # draw buffer every frame (cheap struct move, no pixel copies).
        canvas_box[unsafe_offset=0] = Canvas(
            win.pixels(), win.frame.width, win.frame.height, win.frame.stride
        )

        if win.pending_resize:
            var rw = win.pending_resize_w
            var rh = win.pending_resize_h
            if rw < 1:
                rw = 1
            if rh < 1:
                rh = 1
            win.rebuild_frame(rw, rh)
            cur_w = rw
            cur_h = rh
            canvas_box[unsafe_offset=0] = Canvas(
                win.pixels(),
                win.frame.width,
                win.frame.height,
                win.frame.stride,
            )
            win.pending_resize = False

        var ui = UIContext(
            fonts_box,
            canvas_box,
            state_box,
            dt,
            Int(cur_w),
            Int(cur_h),
            keybinds.copy(),
            1.0,
            font_multiplier,
            Optional[Pointer[Gamepad, MutUntrackedOrigin]](pad_box),
            Optional[Pointer[NavState, MutUntrackedOrigin]](nav_box),
            screen.current,
            not (
                screen.current == 4
                and settings.rebinding_action.byte_length() > 0
            ),
            screen.current != 2 or player.overlay_mode != OVERLAY_NONE,
        )

        library.handle_keyboard(ui, ascii)

        if screen.current == 0:
            login.handle_keyboard(
                win.input.frame_key_pressed(KEY_ENTER)
                and ui.nav_focused_id() < 0,
                app_state,
            )

        canvas_box[unsafe_offset=0].clear_gradient(
            BG_GRADIENT_TOP, BG_GRADIENT_BOTTOM
        )

        player.update_playback(dt)
        if player.is_playing:
            player.progress_sync_timer = player.progress_sync_timer + dt
            player._sync_progress()

        if screen.current == 0:
            login.draw(ui, app_state)
        elif screen.current == 1:
            canvas_box[unsafe_offset=0].clear_gradient(
                BG_GRADIENT_TOP, BG_GRADIENT_BOTTOM
            )
            # Wheel scroll: win.input.wheel_delta accumulates wl_pointer axis
            # events inside poll(). Consume it for the card list.
            if win.input.wheel_delta != 0.0:
                library.handle_scroll(
                    Float32(win.input.wheel_delta), Int(cur_h)
                )
                win.input.wheel_delta = 0.0
            library.draw(ui, app_state, screen, player)
        elif screen.current == 2:
            canvas_box[unsafe_offset=0].clear_gradient(
                BG_GRADIENT_TOP, BG_GRADIENT_BOTTOM
            )
            # Wheel scroll drives the chapter drawer when it is open
            if win.input.wheel_delta != 0.0:
                player.handle_scroll(Float32(win.input.wheel_delta), Int(cur_h))
                win.input.wheel_delta = 0.0

            # Progress sync timer — increment when playing, sync periodically
            if (
                not player.is_playing
                and player.current_time > 0.0
                and (player.duration > 0.0)
            ):
                # Not playing but has position — check if near end for watched mark
                var remaining = player.duration - player.current_time
                if remaining < 1.0:
                    player._mark_track_watched()

            player.draw(ui, screen)
        elif screen.current == 3:
            canvas_box[unsafe_offset=0].clear_gradient(
                BG_GRADIENT_TOP, BG_GRADIENT_BOTTOM
            )
            selection.draw(ui, app_state, screen)
        elif screen.current == 4:
            canvas_box[unsafe_offset=0].clear_gradient(
                BG_GRADIENT_TOP, BG_GRADIENT_BOTTOM
            )
            settings.draw(ui, app_state, screen)

        win.present()

        # Lazy cover fetch
        if screen.current == 1:
            library._fetch_next_cover(app_state, player)

        pad_box[unsafe_offset=0].end_frame()

        # Compositor event pump; False = close requested.
        if not win.poll():
            keep_going = False
        frame_n += 1

    # Cleanup (fonts live in the heap box after the move)
    player.stop_and_unload_stream()
    _eprint("\n[td] player stopped\n")
    pad_box[unsafe_offset=0].close()
    _eprint("[td] gamepad closed\n")
    win.close()
    _eprint("[td] window closed\n")
    fonts_box[unsafe_offset=0].unload()
    _eprint("[td] fonts unloaded\n")

    # Clear the keybind dictionaries BEFORE scope-exit deinits run.
    library.clear_teardown()
    settings.clear_keybinds()
    cfg_keybinds.clear()
    keybinds.clear()
    _eprint("[td] containers cleared\n")

    # Everything the OS must not inherit is closed
    _eprint("[td] clean exit\n")
    _ = external_call["_exit", NoneType](0)

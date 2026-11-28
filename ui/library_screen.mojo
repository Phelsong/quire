from resources.color import Color
from std.collections import Dict, Optional
from std.memory import alloc, Layout, unsafe_memcpy
from std.memory.unsafe_pointer import Pointer
from std.os import path
from std.pathlib import Path
from std.time import perf_counter

from functions.helpers import (
    format_time,
    truncate_string,
    audio_cache_extensions,
)
from functions.ascii import AsciiTable
from functions.plex_bridge import (
    PlexSession,
    get_audiobooks,
    search_audiobooks,
    get_book_detail,
    get_book_tracks,
    get_track_chapters,
    start_play_queue,
    download_track,
    get_thumbnail_url,
    fetch_thumbnail,
    load_cached_cover,
    save_cached_cover,
    get_audio_cache_dir,
    probe_server,
    report_progress,
    mark_watched,
)
from render.imui import UIContext, UIResult, Vec2, Rect, NAV_DOWN, NAV_UP
from resources.imdecode import imdecode
from resources.keys import (
    KEY_BACKSPACE,
    KEY_TAB,
    KEY_ENTER,
    KEY_DELETE,
)
from resources.palette import (
    WHITE,
    LOGIN_BG,
    GREEN,
    INPUT_BG,
    TEXT_BRIGHT,
    TEXT_LIGHT,
    TEXT_DIM,
    ACCENT_DARK,
    ERROR_COLOR,
    BORDER_FOCUS,
    BORDER_IDLE,
    CARD_BG,
    FOOTER_COLOR,
    LIBRARY_BG,
    LIB_CARD_BG,
    LOGOUT_RED,
    DOWNLOAD_BLUE,
    DOWNLOADED_GREEN,
    BTN_DARK_LIB,
    PLACEHOLDER_BG,
    TEXT_MUTED,
    SELECTED_BG,
    PLAYER_BG,
    PLAYER_INFO_BG,
    SLIDER_BG,
    SLIDER_FILL,
    CHAPTER_HIGHLIGHT,
    BTN_CONTROL,
    BULLET,
    CHECKMARK,
)
from resources.plex_objects import (
    PlexTrack,
    PlexChapter,
    LibraryItem,
    ServerItem,
)
from resources.offline_library import (
    load_saved_books,
    search_saved_books,
)
from ui.widgets import TextInput, Button, Checkbox, PlexBookCard
from ui.font import FontSet
from ui import Screen
from ui.icons import ICON_PLAY, ICON_PAUSE, ICON_SETTINGS
from ui.player_screen import PlayerScreen


comptime TAP_SLOP_PX = 12.0
comptime SEARCH_DEBOUNCE_S = 0.35
comptime OFFLINE_REPROBE_S = 30.0


# ---------------------------------------------
# Library screen — browse audiobooks
# ---------------------------------------------


struct LibraryScreen:
    var books: List[PlexBookCard]
    var status_message: String
    var status_color: Color
    var scroll_offset: Float32
    var library_name: String
    var data_loaded: Bool
    var play_requested: Bool  # Set to True when PLAY is clicked
    var play_book_index: Int
    var download_requested: Bool
    var download_book_index: Int
    var delete_requested: Bool
    var delete_book_index: Int

    # Pagination (server-side via Plex X-Plex-Container-Start/Size).
    # page is 0-based; page_size is the fetch chunk; total_size is the
    # whole-library count reported by Plex (may be 0 if unknown).
    var page: Int
    var page_size: Int
    var total_size: Int

    var next_page_requested: Bool
    var prev_page_requested: Bool

    var search_input: TextInput
    var active_search: String  # query reflected in `books` ("" = page mode)
    var search_query_requested: Bool
    var pending_search_query: String
    var search_idle_timer: Float64

    var sync_requested: Bool
    var sync_done: Bool

    # Touch drag-to-scroll. STAGED on start: dragging scrolls and cancels the staging
    var touch_scroll_active: Bool
    var touch_last_y: Float64
    var touch_row_index: Int  # -1 = none
    var touch_moved: Bool
    var touch_tap_index: Int

    var cover_pixels: Dict[String, Optional[Pointer[UInt8, MutUntrackedOrigin]]]
    var cover_sizes: Dict[String, Int]
    var cover_queue: List[String]
    var covers_done: Dict[String, Bool]
    var downloaded_cache: Dict[String, Bool]

    # Downloads pinned to the head of every page/search
    var pinned_books: List[PlexBookCard]

    def __init__(out self, screen_w: Int, screen_h: Int):
        self.books = List[PlexBookCard]()
        self.status_message = ""
        self.status_color = TEXT_DIM
        self.scroll_offset = 0.0
        self.library_name = "Libraries"
        self.data_loaded = False
        self.play_requested = False
        self.play_book_index = -1
        self.download_requested = False
        self.download_book_index = -1
        self.delete_requested = False
        self.delete_book_index = -1
        self.touch_scroll_active = False
        self.touch_last_y = 0.0
        self.touch_row_index = -1
        self.touch_moved = False
        self.touch_tap_index = -1

        self.page = 0
        self.page_size = 25
        self.total_size = 0
        self.next_page_requested = False
        self.prev_page_requested = False

        self.cover_pixels = Dict[
            String, Optional[Pointer[UInt8, MutUntrackedOrigin]]
        ]()
        self.cover_sizes = Dict[String, Int]()
        self.cover_queue = List[String]()
        self.covers_done = Dict[String, Bool]()
        self.downloaded_cache = Dict[String, Bool]()
        self.pinned_books = List[PlexBookCard]()

        self.search_input = TextInput(
            "",
            "Search title or author...",
            False,
            Rect(0.0, 0.0, 1.0, 1.0),
            INPUT_BG,
            TEXT_BRIGHT,
        )
        self.active_search = ""
        self.search_query_requested = False
        self.pending_search_query = ""
        self.search_idle_timer = 0.0
        self.sync_requested = False
        self.sync_done = False

    def load_data(mut self, mut app_state: PlexSession) raises:
        """Fetch audiobooks from Plex and populate the book list.

        Uses the current page/page_size for server-side pagination via Plex's
        X-Plex-Container-Start/Size headers. Stores total_size for page count.
        Resets the search filter.
        """
        self.status_message = "Loading page " + String(self.page + 1) + "..."
        self.status_color = TEXT_DIM

        var saved = load_saved_books()
        var offline_books = List[PlexBookCard]()
        self.pinned_books = List[PlexBookCard]()
        for i in range(len(saved)):
            ref meta = saved[i]
            var card = meta.to_card()
            offline_books.append(card)
            self.pinned_books.append(card)
            self.downloaded_cache[meta.rating_key] = True

        if app_state.offline and not self._offline_probe_ok(app_state):
            if app_state.library_name.byte_length() > 0:
                self.library_name = app_state.library_name
            self._show_offline_list(offline_books^)
            return

        var token = app_state.server_token
        if token.byte_length() == 0:
            token = app_state.account_token

        # Guard: no token available — offline mode.
        if token.byte_length() == 0:
            self.books = offline_books^
            self.total_size = len(self.books)
            var n = String(len(self.books))
            if len(self.books) > 0:
                self.status_message = (
                    "Offline — showing " + n + " downloaded books"
                )
                self.status_color = TEXT_DIM
            else:
                self.status_message = "Not authenticated"
                self.status_color = ERROR_COLOR
            self.scroll_offset = 0.0
            self.active_search = ""
            self.cover_queue = List[String]()
            self.data_loaded = True
            return

        # Guard: no library selected
        if app_state.library_id.byte_length() == 0:
            self.status_message = "No library selected"
            self.status_color = ERROR_COLOR
            self.data_loaded = True
            return

        try:
            var start = self.page * self.page_size
            var result = get_audiobooks(
                app_state.server_url,
                token,
                app_state.library_id,
                start=start,
                size=self.page_size,
                client_id=app_state.client_id,
            )

            if result.error_code != 0:
                self.status_message = "Server error " + String(
                    result.error_code
                )
                self.status_color = ERROR_COLOR
                # The server answered but errored: offline rows are better
                # than an empty page.
                if len(offline_books) > 0:
                    self.books = offline_books^
                    self.total_size = len(self.books)
                    self.scroll_offset = 0.0
                    self.active_search = ""
            else:
                app_state.offline = False
                if not self.sync_done:
                    self.sync_requested = True

                self.books = result.items.copy()

                self.total_size = result.total_size
                self.library_name = app_state.library_name
                var page_count = self._page_count()
                self.status_message = (
                    "Page "
                    + String(self.page + 1)
                    + " of "
                    + String(page_count)
                    + "  ("
                    + String(len(result.items))
                    + " books)"
                )
                self.status_color = GREEN
                self.scroll_offset = 0.0
                self.active_search = ""
        except e:
            # Server unreachable use the offline library
            print("[Quire] library fetch failed, using offline: " + String(e))
            app_state.mark_offline()
            self._show_offline_list(offline_books^)
            return

        self._sort_books_for_display()
        self.cover_queue = List[String]()
        self.data_loaded = True

    def _show_offline_list(mut self, var books: List[PlexBookCard]) raises:
        """Render the sidecar library as the (offline) book list.
        Consumes `books` (the caller's list moves here)."""
        self.books = books^
        self.total_size = len(self.books)
        if len(self.books) > 0:
            self.status_message = (
                "Offline — showing "
                + String(len(self.books))
                + " downloaded books"
            )
            self.status_color = TEXT_DIM
        else:
            self.status_message = "Offline — no downloaded books"
            self.status_color = TEXT_DIM
        self.scroll_offset = 0.0
        self.active_search = ""
        self.cover_queue = List[String]()
        self.data_loaded = True

    def _offline_probe_ok(mut self, mut app_state: PlexSession) -> Bool:
        """One throttled reachability probe for the known-offline state."""
        var now = perf_counter()
        if now - app_state.last_offline_probe_s < OFFLINE_REPROBE_S:
            return False
        app_state.last_offline_probe_s = now

        var token = app_state.server_token
        if token.byte_length() == 0:
            token = app_state.account_token
        var probe = probe_server(
            app_state.server_url, token, app_state.client_id
        )
        if probe.ok:
            app_state.offline = False
            return True
        return False

    def _page_count(self) -> Int:
        """Total number of pages, or 1 if total_size is unknown (0)."""
        if self.total_size <= 0:
            return 1
        var pages = self.total_size // self.page_size
        if self.total_size % self.page_size != 0:
            pages += 1
        if pages < 1:
            pages = 1
        return pages

    def _is_downloaded(mut self, rating_key: String) raises -> Bool:
        """True if the book's first track is cached in the audio directory.

        Results are memoized per rating_key"""
        if rating_key in self.downloaded_cache:
            return self.downloaded_cache[rating_key]

        var extensions = audio_cache_extensions()
        var cache_dir = get_audio_cache_dir()
        var found = False
        for i in range(len(extensions)):
            var candidate = cache_dir + "/" + rating_key + "." + extensions[i]
            if path.exists(Path(candidate)):
                found = True
                break
        self.downloaded_cache[rating_key] = found
        return found

    def _sort_books_for_display(mut self) raises:
        """Pin downloaded + in-progress books to the top of the list."""
        if len(self.books) == 0 and len(self.pinned_books) == 0:
            return

        var seen = List[String]()
        var pinned_head = List[PlexBookCard]()
        for i in range(len(self.pinned_books)):
            var pinned = self.pinned_books[i]
            seen.append(pinned.rating_key)
            pinned_head.append(pinned)

        var rows = List[PlexBookCard]()
        for i in range(len(self.books)):
            var book = self.books[i]
            var duplicate = False
            for j in range(len(seen)):
                if seen[j] == book.rating_key:
                    duplicate = True
                    break
            if not duplicate:
                rows.append(book)

        var in_progress = List[PlexBookCard]()
        var rest = List[PlexBookCard]()
        for i in range(len(rows)):
            var book = rows[i]
            if book.view_offset_ms > 0 and (
                book.viewed_leaf_count < book.leaf_count or book.leaf_count == 0
            ):
                in_progress.append(book)
            else:
                rest.append(book)

        var hoisted = List[PlexBookCard]()
        for i in range(len(pinned_head)):
            hoisted.append(pinned_head[i])
        for i in range(len(in_progress)):
            hoisted.append(in_progress[i])
        for i in range(len(rest)):
            hoisted.append(rest[i])
        self.books = hoisted^

    def run_search(mut self, mut app_state: PlexSession, query: String) raises:
        """Fetch server-side search results for `query` and replace `books`."""
        if query.byte_length() == 0:
            self.active_search = ""
            self.load_data(app_state)
            return

        self.status_message = 'Searching "' + query + '"...'
        self.status_color = TEXT_DIM

        if app_state.offline:
            self._search_downloaded(query)
            return

        var token = app_state.server_token
        if token.byte_length() == 0:
            token = app_state.account_token

        try:
            var result = search_audiobooks(
                app_state.server_url,
                token,
                app_state.library_id,
                query,
                client_id=app_state.client_id,
            )
            if result.error_code != 0:
                self.status_message = "Search failed (server error)"
                self.status_color = ERROR_COLOR
                return
            app_state.offline = False
            self.books = result.items.copy()
            self.active_search = query
            self.status_message = (
                'Search "'
                + query
                + '" — '
                + String(len(self.books))
                + " results"
            )
            self.status_color = GREEN
            self.scroll_offset = 0.0
        except e:
            print("[Quire] search failed, using offline: " + String(e))
            app_state.mark_offline()
            self._search_downloaded(query)
            return

        self._sort_books_for_display()
        self.cover_queue = List[String]()

    def _search_downloaded(mut self, query: String) raises:
        """Offline search fallback"""
        var matches = search_saved_books(query)
        self.books = matches^
        self.total_size = len(self.books)
        self.active_search = query
        self.scroll_offset = 0.0
        if len(self.books) > 0:
            self.status_message = (
                "Offline — showing "
                + String(len(self.books))
                + " matches from downloaded books"
            )
            self.status_color = TEXT_DIM
        else:
            self.status_message = "Offline — no downloads match"
            self.status_color = TEXT_DIM

        self._sort_books_for_display()
        self.cover_queue = List[String]()

    def _decode_cover(
        mut self, rating_key: String, var image_data: List[UInt8]
    ) raises:
        """Decode thumbnail bytes and cache the RGBA pixels for blitting."""
        if image_data.byte_length() == 0:
            return

        var decoded = imdecode(image_data^)
        var n = decoded.width * decoded.height * 4
        var layout = Layout[UInt8](count=n)
        var dst = alloc(layout).unsafe_leak()
        unsafe_memcpy(
            dest=Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=Int(dst)
            ),
            src=Pointer[UInt8, MutUntrackedOrigin](
                unsafe_from_address=Int(decoded.pixels.unsafe_ptr())
            ),
            count=n,
        )
        self.cover_pixels[rating_key] = Optional[
            Pointer[UInt8, MutUntrackedOrigin]
        ](Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst)))
        self.cover_sizes[rating_key] = decoded.width * 1000000 + decoded.height

    def _fetch_next_cover(
        mut self, app_state: PlexSession, player: PlayerScreen
    ) raises:
        """Fetch ONE queued cover per call (blocking HTTP)."""
        while len(self.cover_queue) > 0:
            var rating_key = self.cover_queue[0]
            if rating_key in self.covers_done:
                _ = self.cover_queue.pop(0)
                continue
            break

        if len(self.cover_queue) == 0:
            return

        var rating_key = self.cover_queue[0]
        _ = self.cover_queue.pop(0)
        self.covers_done[rating_key] = True

        var thumb_path = ""
        if rating_key == player.book_id:
            thumb_path = player.book_thumb
        else:
            for i in range(len(self.books)):
                if self.books[i].rating_key == rating_key:
                    thumb_path = self.books[i].thumb
                    break
        if thumb_path.byte_length() == 0:
            return

        var token = app_state.server_token
        if token.byte_length() == 0:
            token = app_state.account_token

        var thumb_url = get_thumbnail_url(
            app_state.server_url, thumb_path, token, 160, 160
        )
        if thumb_url.byte_length() == 0:
            return

        var image_data = load_cached_cover(rating_key, 160, 160)
        if image_data.byte_length() == 0 and not app_state.offline:
            image_data = fetch_thumbnail(thumb_url)
            save_cached_cover(rating_key, 160, 160, image_data)

        self._decode_cover(rating_key, image_data^)

    def handle_keyboard(mut self, mut ui: UIContext, ascii: AsciiTable):
        """Route keyboard input to the search bar when it has focus."""
        if not self.search_input.is_focused:
            return

        var cp = ui.char_pressed()
        while cp != 0:
            self.search_input.handle_char(Int(cp), ascii)
            self.search_idle_timer = 0.0
            cp = ui.char_pressed()

        if ui.key_pressed(KEY_BACKSPACE):
            self.search_input.handle_backspace()
            self.search_idle_timer = 0.0

        if ui.key_pressed(KEY_ENTER):
            if self.search_input.text != self.active_search:
                self.search_query_requested = True
                self.pending_search_query = self.search_input.text
            self.search_idle_timer = 0.0

    def clear_teardown(mut self):
        """Drop big container state before scope exit.

        Emptying them here frees those allocations on
        this side so the implicit deinits never release shared storage
        twice."""
        self.books = List[PlexBookCard]()
        self.pinned_books = List[PlexBookCard]()
        self.downloaded_cache = Dict[String, Bool]()
        self.covers_done = Dict[String, Bool]()
        self.cover_queue = List[String]()
        self.cover_pixels = Dict[
            String, Optional[Pointer[UInt8, MutUntrackedOrigin]]
        ]()
        self.cover_sizes = Dict[String, Int]()

    def handle_scroll(mut self, wheel_delta: Float32, screen_h: Int):
        """Handle mouse wheel scrolling."""
        if len(self.books) == 0:
            return

        # Design-pixel row layout (must match draw)
        var header_h = 115.0  # header + search bar + status
        var row_h = 176.0
        var row_gap = 20.0
        var total_height = (
            Float64(len(self.books)) * (row_h + row_gap) - row_gap
        )
        var visible_height = Float64(screen_h) - header_h - 30.0

        if total_height <= visible_height:
            self.scroll_offset = 0.0
            return

        self.scroll_offset += wheel_delta * 40.0
        var max_scroll = Float32(total_height - visible_height - 300)
        if self.scroll_offset < 0.0:
            self.scroll_offset = 0.0
        elif self.scroll_offset > max_scroll:
            self.scroll_offset = max_scroll

    def _touch_in_list(
        self, ui: UIContext, list_top: Float64, list_bottom: Float64
    ) -> Bool:
        """True if the active press point is inside the scrollable list."""
        var mouse_y = Float64(ui.mouse_pos.y)
        return mouse_y >= list_top and mouse_y < list_bottom

    def _handle_touch_scroll(
        mut self,
        mut ui: UIContext,
        list_top: Float64,
        list_bottom: Float64,
        max_scroll: Float32,
        row_hit: Int,
    ) -> Bool:
        """One touch-drag scroll step; returns True if a tap should fire.

        Touch lifecycle mapped to scroll:
          press   → stage `row_hit` (touch_row_index), begin tracking
          motion  → scroll by the drag delta (1:1 finger travel); movement
                    past TAP_SLOP_PX cancels the staged row
          release → no drag = tap → True (caller activates the staged row)

        Mouse input passes straight through (returns False; mouse clicks
        keep their own press-edge path). Keys off ui.press_is_touch.
        """
        if not ui.mouse_down:
            # Release: a still-staged row that never dragged = tap.
            var was_tap = (
                self.touch_scroll_active
                and not self.touch_moved
                and self.touch_row_index >= 0
            )
            if was_tap:
                self.touch_tap_index = self.touch_row_index
            self.touch_scroll_active = False
            self.touch_row_index = -1
            self.touch_moved = False
            return was_tap

        if not ui.press_is_touch:
            return False  # mouse drag: nothing to do here

        if not self.touch_scroll_active:
            # Press starts tracking (only inside the scrollable region).
            if not self._touch_in_list(ui, list_top, list_bottom):
                return False
            self.touch_scroll_active = True
            self.touch_last_y = Float64(ui.mouse_pos.y)
            self.touch_row_index = row_hit
            self.touch_moved = False
            return False

        # Active touch drag: scroll by finger delta (screen px → design px).
        var dy_screen = Float64(ui.mouse_pos.y) - self.touch_last_y
        self.touch_last_y = Float64(ui.mouse_pos.y)
        if dy_screen != 0.0:
            var dy_design = dy_screen / Float64(ui.ui_scale)
            self.scroll_offset = Float32(
                Float64(self.scroll_offset) - dy_design
            )
        var moved_px = dy_screen if dy_screen > 0.0 else -dy_screen
        if moved_px > TAP_SLOP_PX:
            self.touch_moved = True
        if self.touch_moved:
            self._clamp_scroll(max_scroll)
        return False

    def _clamp_scroll(mut self, max_scroll: Float32):
        """Keep touch-drag scroll_offset inside [0, max_scroll]."""
        if self.scroll_offset < 0.0:
            self.scroll_offset = 0.0
        elif self.scroll_offset > max_scroll:
            self.scroll_offset = max_scroll

    def draw(
        mut self,
        mut ui: UIContext,
        mut app_state: PlexSession,
        mut screen: Screen,
        mut player: PlayerScreen,
    ) raises:
        """Render the entire library screen (immediate-mode)."""
        var sw_design = Float64(ui.screen_w) / Float64(ui.ui_scale)
        var sh_design = Float64(ui.screen_h) / Float64(ui.ui_scale)

        # --- Header bar ---
        var header_h = 60.0
        ui.panel_bg(0.0, 0.0, sw_design, header_h, LIBRARY_BG)

        # Library title (centered)
        ui.move_to(0.0, 16.0)
        ui.label_centered(self.library_name, 22, GREEN)

        # Settings button (right side)
        var settings_w = sw_design * 0.12
        var btn_h = 40.0
        var settings_result = ui.button_at(
            ICON_SETTINGS,
            sw_design - settings_w - 20.0,
            7.0,
            settings_w,
            btn_h,
            BTN_DARK_LIB,
            TEXT_LIGHT,
            Color(55, 64, 80, 255),
        )
        if settings_result.clicked:
            screen.current = 4  # Settings screen
            return

        # --- Search bar ---
        var search_y = header_h + 14.0
        var search_h = 80.0
        var search_w = sw_design * 0.6
        var search_x = (sw_design - search_w) / 2.0
        var search_bounds = ui.rect(search_x, search_y, search_w, search_h)
        # Spatial-nav: the search field is a chrome node; A focuses it for
        # typing (gamepad users get the on-screen keyboard via a keyboard
        # device, mouse users click as before).
        var search_nav = ui.nav_node(search_bounds)
        if ui.nav_focused(search_nav):
            ui.focus_ring(search_bounds)
        if ui.nav_activated(search_nav):
            var search_center = Vec2(
                Float64(search_bounds.x + search_bounds.width / 2.0),
                Float64(search_bounds.y + search_bounds.height / 2.0),
            )
            self.search_input.handle_click(search_center)
            ui.item_clicked = True
        self.search_input.bounds = search_bounds
        if ui.mouse_pressed:
            self.search_input.handle_click(ui.mouse_pos)
            if ui._hit(search_bounds):
                ui.item_clicked = True
        # Draw the search input box
        self.search_input.draw(ui, 20, ui.dt)

        # --- Status + pagination line ---
        var status_y = search_y + search_h + 4.0
        var page_count = self._page_count()

        if ui.check_keybind("page_prev") and self.page > 0:
            self.prev_page_requested = True
        if (
            ui.check_keybind("page_next")
            and self.page + 1 < page_count
            and len(self.books) > 0
        ):
            self.next_page_requested = True

        var prev_w = 70.0
        var prev_fit_w = ui.fitted_button_w("PREV", 22, prev_w)
        if self.page > 0:
            var prev_result = ui.button_at(
                "PREV",
                20.0,
                status_y - 2.0,
                prev_w,
                36.0,
                BTN_DARK_LIB,
                TEXT_LIGHT,
                Color(55, 64, 80, 255),
            )
            if prev_result.clicked:
                self.prev_page_requested = True
        else:
            # Dim disabled PREV for visual consistency; NOT focusable
            # (region -1): a dead control must never trap a spatial-nav
            # walk in the header.
            _ = ui.button_at(
                "PREV",
                20.0,
                status_y - 2.0,
                prev_w,
                36.0,
                CARD_BG,
                TEXT_MUTED,
                CARD_BG,
                region=-1,
            )

        # Status message (center).
        if self.status_message.byte_length() > 0:
            ui.move_to(20.0 + prev_fit_w + 12.0, status_y)
            ui.label(self.status_message, 16, self.status_color)

        # NEXT button (right)
        var next_w = 70.0
        var next_fit_w = ui.fitted_button_w("NEXT", 22, next_w)
        var next_x = sw_design - 20.0 - next_fit_w
        if self.page + 1 < page_count and len(self.books) > 0:
            var next_result = ui.button_at(
                "NEXT",
                next_x,
                status_y - 2.0,
                next_w,
                36.0,
                BTN_DARK_LIB,
                TEXT_LIGHT,
                Color(55, 64, 80, 255),
            )
            if next_result.clicked:
                self.next_page_requested = True
        else:
            _ = ui.button_at(
                "NEXT",
                next_x,
                status_y - 2.0,
                next_w,
                36.0,
                CARD_BG,
                TEXT_MUTED,
                CARD_BG,
                region=-1,
            )

        if self.search_input.text != self.active_search:
            if not self.search_query_requested:
                self.search_idle_timer += ui.dt
                if (
                    self.search_idle_timer >= SEARCH_DEBOUNCE_S
                    or not self.search_input.is_focused
                ):
                    self.search_query_requested = True
                    self.pending_search_query = self.search_input.text
        else:
            self.search_idle_timer = 0.0

        # Scrollable book list
        var bar_h = 128.0
        var has_now_playing = player.book_title.byte_length() > 0
        var list_bottom = sh_design - 10.0
        if has_now_playing:
            list_bottom = sh_design - bar_h - 6.0
        # Clear the pagination row (buttons end at status_y + x) with padding
        var list_top = status_y + 54.0
        var list_height = list_bottom - list_top

        # Touch drag-to-scroll scroll bounds (same row metrics as below).
        var touch_row_h = 180.0
        var touch_row_gap = 16.0
        var touch_total_h = (
            Float64(len(self.books)) * (touch_row_h + touch_row_gap)
            - touch_row_gap
        )
        var touch_max_scroll = Float32(0.0)
        if touch_total_h > Float64(list_height):
            touch_max_scroll = Float32(touch_total_h - Float64(list_height))

        var row_hit = -1
        if ui.mouse_down and ui.press_is_touch:
            var hit_design_y = (
                Float64(ui.mouse_pos.y) / Float64(ui.ui_scale)
                - list_top
                + Float64(self.scroll_offset) / Float64(ui.ui_scale)
            )
            if hit_design_y >= 0.0:
                var stride = touch_row_h + touch_row_gap
                var idx = Int(hit_design_y / stride)
                if idx >= 0 and idx < len(self.books):
                    # Must be inside the row body, not the gap.
                    if hit_design_y - Float64(idx) * stride < touch_row_h:
                        row_hit = idx

        var tap_fired = self._handle_touch_scroll(
            ui, list_top, list_bottom, touch_max_scroll, row_hit
        )

        # region for spatial-nav
        var nav_scroll_design = Float64(self.scroll_offset) / Float64(
            ui.ui_scale
        )
        var nav_has_above = nav_scroll_design > 0.5
        var nav_has_below = (touch_total_h - nav_scroll_design) > Float64(
            list_height
        ) + 0.5
        ui.nav_scroll_hint(1, nav_has_above, nav_has_below)

        var nav_stride = 196.0  # row_h + row_gap

        # Gamepad edge-scrolld
        if ui.nav_scroll_edge(1, NAV_DOWN):
            self.scroll_offset = Float32(
                Float64(self.scroll_offset) + nav_stride * Float64(ui.ui_scale)
            )
            self._clamp_scroll(touch_max_scroll)
        elif ui.nav_scroll_edge(1, NAV_UP):
            self.scroll_offset = Float32(
                Float64(self.scroll_offset) - nav_stride * Float64(ui.ui_scale)
            )
            self._clamp_scroll(touch_max_scroll)

        ui.begin_clip(0.0, list_top, sw_design, list_height)

        var row_pad = 20.0
        var row_gap = 16.0
        var row_h = 180.0
        var inner_pad = 16.0

        # scroll_offset is in screen px; convert to design px
        var scroll_design = Float64(self.scroll_offset) / Float64(ui.ui_scale)
        var list_y_design = list_top - scroll_design

        # `books` holds either the current page or the search results.
        for i in range(len(self.books)):
            var row_y = list_y_design + Float64(i) * (row_h + row_gap)
            var book = self.books[i]

            if row_y + row_h < list_top:
                continue
            if row_y > list_bottom:
                break

            # Queue this row's cover for lazy fetchd
            var already_queued = False
            for queued_key in self.cover_queue:
                if queued_key == book.rating_key:
                    already_queued = True
                    break
            if not already_queued:
                self.cover_queue.append(book.rating_key)

            # Row background
            var row_w = sw_design - row_pad * 4.0
            var row_rect = ui.rect(row_pad, row_y, row_w, row_h)
            var row_nav = ui.nav_node(row_rect, 1)
            var row_activated = ui.nav_activated(row_nav)
            var row_hover = ui._hit(row_rect)
            if row_hover:
                ui.card(
                    row_pad, row_y, row_w, row_h, SELECTED_BG, roundness=0.08
                )
            if ui.nav_focused(row_nav):
                ui.focus_ring(row_rect)

            # --- Square cover (left) ---
            var cover_size = row_h - inner_pad * 2.0
            var cover_x = row_pad + inner_pad
            var cover_y = row_y + inner_pad

            # Cached cover blit
            var has_cover = False
            if book.rating_key in self.cover_pixels:
                var cover_opt = self.cover_pixels[book.rating_key]
                if cover_opt:
                    var pixels = cover_opt.value()
                    var packed = self.cover_sizes[book.rating_key]
                    var src_w = packed // 1000000
                    var src_h = packed % 1000000
                    # canvas is sxcreen-px: scale design coords up.
                    var s = Float64(ui.ui_scale)
                    ui.canvas().blit_rgba(
                        pixels,
                        src_w,
                        src_h,
                        src_w * 4,
                        cover_x * s,
                        cover_y * s,
                        cover_size * s,
                        cover_size * s,
                    )
                    has_cover = True
            if not has_cover:
                ui.card(
                    cover_x,
                    cover_y,
                    cover_size,
                    cover_size,
                    PLACEHOLDER_BG,
                    roundness=0.08,
                )

            # Book info
            var info_x = cover_x + cover_size + 14.0
            var info_w = row_w - cover_size - inner_pad * 2.0 - 14.0
            var title_y = row_y + (row_h - 66.0) / 2.0

            # Title (truncated if too long)
            var title_text = book.title
            var title_meas = ui._measure_text(title_text, 16)
            if title_meas.x > Float32(info_w) * ui.font_scale:
                var max_chars = Int(info_w / 9.0)
                if max_chars > 3:
                    title_text = (
                        truncate_string(title_text, max_chars - 3) + "..."
                    )
                else:
                    title_text = truncate_string(title_text, max_chars)
            else:
                title_text = title_text

            ui.move_to(info_x, title_y)
            ui.label(title_text, 32, TEXT_BRIGHT)

            # Author
            ui.move_to(info_x, title_y + 40.0)
            ui.label(book.author, 20, TEXT_DIM)

            # Downloaded badge
            var progress_text = "Not Started"
            if book.duration_ms > 0:
                if (
                    book.viewed_leaf_count == book.leaf_count
                    and book.leaf_count > 0
                ):
                    progress_text = "Finished"
                elif book.view_offset_ms > 0:
                    var pct = (
                        Float64(book.view_offset_ms)
                        / Float64(book.duration_ms)
                        * 100.0
                    )
                    var pct_str = String(Int(pct))
                    progress_text = (
                        pct_str
                        + "% "
                        + format_time(Float64(book.view_offset_ms) / 1000.0)
                    )
                else:
                    progress_text = format_time(
                        Float64(book.duration_ms) / 1000.0
                    )

            # Hoisted rows are flagged
            var badge_text = progress_text
            if self._is_downloaded(book.rating_key):
                badge_text = progress_text + "  ·  DOWNLOADED"

            ui.move_to(info_x, title_y + 70.0)
            ui.label(badge_text, 14, GREEN)

            # Row actions (right side): SAVE/DELETE/PLAY
            var downloaded = self._is_downloaded(book.rating_key)
            var action_label = "SAVE"
            var action_color = DOWNLOAD_BLUE
            if downloaded:
                action_label = "DELETE"
                action_color = LOGOUT_RED
            var play_w = 60.0
            var play_h = 60.0
            var save_w = 60.0
            var save_gap = 40.0
            # The action button auto-widens to fit its label
            var save_fit_w = ui.fitted_button_w(action_label, 26, save_w)
            var play_x = row_pad + row_w - inner_pad - play_w - 100
            var play_y = row_y + (row_h - play_h) / 2.0
            var save_x = play_x - save_gap - save_fit_w

            var save_result = ui.button_at(
                action_label,
                save_x,
                play_y,
                save_w,
                play_h,
                action_color,
                TEXT_LIGHT,
                SELECTED_BG,
                region=1,
            )
            if save_result.clicked:
                if downloaded:
                    self.delete_requested = True
                    self.delete_book_index = i
                else:
                    self.download_requested = True
                    self.download_book_index = i
                ui.item_clicked = True
                ui.end_clip()
                return

            var play_result = ui.button_at(
                ICON_PLAY,
                play_x,
                play_y,
                play_w,
                play_h,
                GREEN,
                ACCENT_DARK,
                SELECTED_BG,
                region=1,
            )
            if play_result.clicked:
                self.play_requested = True
                # `books` holds either the page or search results; direct.
                self.play_book_index = i
                screen.current = 2
                ui.item_clicked = True
                ui.end_clip()
                return

            # Full-row click target: clicking anywhere else on a row plays
            # it. Checked AFTER the PLAY button so the button wins when both
            # contain the press; _clicked() consumes via item_clicked.
            # Touch presses are excluded — they stage via the touch handler
            # (drag = scroll would otherwise open a book mid-scroll) and
            # complete as taps on release.
            var row_click_allowed = not ui.press_is_touch
            if row_activated or (row_click_allowed and ui._clicked(row_rect)):
                self.play_requested = True
                # `books` holds either the page or search results; direct.
                self.play_book_index = i
                screen.current = 2
                ui.item_clicked = True
                ui.end_clip()
                return

        ui.end_clip()

        if tap_fired:
            var tap_idx = self.touch_tap_index
            self.touch_tap_index = -1
            if tap_idx >= 0 and tap_idx < len(self.books):
                self.play_requested = True
                self.play_book_index = tap_idx
                screen.current = 2
                ui.item_clicked = True
                return

        if has_now_playing:
            var np_queued = False
            for queued_key in self.cover_queue:
                if queued_key == player.book_id:
                    np_queued = True
                    break
            if not np_queued and player.book_id not in self.covers_done:
                self.cover_queue.append(player.book_id)

        # ----------------------------------
        # Now-playing bar (bottom of screen)
        # ----------------------------------
        if not has_now_playing:
            return

        var bar_y = sh_design - bar_h
        ui.panel_bg(0, bar_y, sw_design, bar_h, PLAYER_INFO_BG)

        # Accent progress line along the bar's top edge.
        if player.duration > 0.0:
            var frac = player.current_time / player.duration
            if frac < 0.0:
                frac = 0.0
            if frac > 1.0:
                frac = 1.0
            ui.panel_bg(0, bar_y, sw_design * frac, 6.0, SLIDER_FILL)

        # Cover thumb (left)
        var np_cover_x = row_pad + inner_pad
        var np_cover_size = bar_h - 24.0
        var np_has_thumb = False
        if player.book_id in self.cover_pixels:
            var np_cover_opt = self.cover_pixels[player.book_id]
            if np_cover_opt:
                var np_pixels = np_cover_opt.value()
                var np_packed = self.cover_sizes[player.book_id]
                var np_src_w = np_packed // 1000000
                var np_src_h = np_packed % 1000000
                var s = Float64(ui.ui_scale)
                ui.canvas().blit_rgba(
                    np_pixels,
                    np_src_w,
                    np_src_h,
                    np_src_w * 4,
                    np_cover_x * s,
                    (bar_y + 12.0) * s,
                    np_cover_size * s,
                    np_cover_size * s,
                )
                np_has_thumb = True
        if not np_has_thumb:
            ui.card(
                np_cover_x,
                bar_y + 12.0,
                np_cover_size,
                np_cover_size,
                PLACEHOLDER_BG,
                roundness=0.06,
            )

        # Title + author (right of thumb), vertically centered.
        var np_text_x = np_cover_x + np_cover_size + 18.0
        var np_text_w = sw_design - np_text_x - 300.0
        var np_title = player.book_title
        var np_title_size = 22
        var np_meas = ui._measure_text(np_title, np_title_size)
        if np_meas.x > Float32(np_text_w) * ui.font_scale:
            var np_max_chars = Int(np_text_w / 12.0)
            if np_max_chars > 3:
                np_title = truncate_string(np_title, np_max_chars - 3) + "..."
            else:
                np_title = truncate_string(np_title, np_max_chars)
        ui.move_to(np_text_x, bar_y + 26.0)
        ui.label(np_title, np_title_size, TEXT_BRIGHT)
        ui.move_to(np_text_x, bar_y + 62.0)
        ui.label(player.book_author, 18, TEXT_DIM)

        # Time display (right of text).
        var np_time_x = sw_design - 300.0
        ui.move_to(np_time_x, bar_y + 46.0)
        ui.label(
            format_time(player.current_time)
            + " / "
            + format_time(player.duration),
            18,
            TEXT_LIGHT,
        )

        # Play/pause toggle (far right)
        var np_btn_w = 90.0
        var np_btn_h = 76.0
        var np_btn = ui.button_at(
            ICON_PAUSE if player.is_playing else ICON_PLAY,
            sw_design - row_pad - np_btn_w - 100.0,
            bar_y + (bar_h - np_btn_h) / 2.0,
            np_btn_w,
            np_btn_h,
            GREEN,
            ACCENT_DARK,
            SELECTED_BG,
        )
        if np_btn.clicked:
            player.toggle_playback()
            ui.item_clicked = True

        # Whole-bar click target (album art included)
        var open_rect = ui.rect(0.0, bar_y, sw_design, bar_h)
        if ui._clicked(open_rect):
            screen.current = 2

# Live-server playback decision probe for the opus/mka transition:
# resolves playback for "Is It Wrong to Try to Pick Up Girls in a
# Dungeon?, Vol. 3" (ratingKey 100755, single track 100756, file.mka,
# opus-in-matroska) through the app's exact decision code, then decodes
# the resolved stream with the app's own AudioPipe.
#
# Run: pixi run mojo -I . tests/test_playback_decision.mojo
from functions.plex_bridge import get_playback_decision
from functions.audio_pipe import AudioPipe
from std.time import sleep
from resources.config import load_config


def main() raises:
    var cfg = load_config()
    if cfg.server_url.byte_length() == 0:
        print("FAIL: no config / server_url")
        return
    print("server:", cfg.server_url)

    var decision = get_playback_decision(
        cfg.server_url,
        cfg.server_token,
        "/library/metadata/100756",
        "quire-decision-test",
        cfg.client_id,
    )
    print("decision_code:", decision.decision_code)
    print("is_direct_play:", decision.is_direct_play)
    print("stream_url:", decision.stream_url)

    if decision.stream_url.byte_length() == 0:
        print("FAIL: empty stream_url")
        return

    # Token-annotate like the player does, then decode with AudioPipe.
    var url = decision.stream_url
    var sep = "?"
    if url.find("?") >= 0:
        sep = "&"
    var full_url = url + sep + "X-Plex-Token=" + cfg.server_token

    var ap = AudioPipe()
    var ok = ap.start(full_url, 0.0, 1.0, is_local=False)
    if not ok:
        print("FAIL: AudioPipe spawn failed")
        return

    var got = False
    var frames = 0
    var polls = 0
    while polls < 2000 and not got:
        polls += 1
        sleep(0.01)
        var chunk = ap.read_chunk()
        if chunk.frame_count > 0:
            got = True
            frames = chunk.frame_count
        elif ap.reached_end():
            break
    ap.stop()
    if got:
        print("PCM OK: first chunk after", polls, "polls,", frames, "frames")
    else:
        print("FAIL: no PCM from decision stream")

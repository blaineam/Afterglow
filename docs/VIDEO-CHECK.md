# Video check on the phone

A wearer reported every video in the in-app browser black with its sound playing (iPhone 17 Pro
Max, iOS 27.2.1, 2026-12-17). The work of 2026-12-18 answers the ways that can happen, but **none
of it has run on a phone**: no Simulator, browser or device was used. What ran is the script's
logic under node (`zsh Tools/test_video_mirror.sh`, 41 tests against a stand-in page) and one
build of the app and its tests. This page is what to try and what the log will say.

The log is `Documents/session.log` in the app's folder (Files, On My iPhone, Afterglow); the
launch before is `session-previous.log`. Lines from the page start `[WebXR] page log: [Afterglow]`,
and those from a player in an iframe add `[frame <host>]`.

## What to try

Do each in the browser window, wait ten seconds with the video playing, then the next.

1. **A clear stream on a video site.** An ordinary free video. Expect a picture inside two seconds.
2. **An embedded player.** A page on some other site with a video site's player in it (an iframe).
3. **A protected title.** A rental, a film or a subscription stream. Expect no picture, and a
   notice with a lock on the tabs' row for six seconds: "This video is protected and can't be
   shown here". A pinch on it dismisses it. It shows once for a page and not within half a
   minute of the last one, whatever the page posts.
4. **A local video.** Files or Photos in the app, an ordinary recording.
5. **An edited Photos video.** One trimmed, cropped or filtered in Photos, and a slow-motion one.

Also worth one try each: a video paused and scrolled, a player's full-screen button, and a page
whose video sits in a scaled or animated box (a carousel).

## What the lines mean

In the order they should appear for one browser video:

| Line | Meaning |
| --- | --- |
| `video 1: stream 1920x1080 on <host>` | The mirror found a playing video. `stream` is one the page builds itself, `file` and `hls` have an http(s) address, `keys attached` means DRM may be in use. **No such line at all** means the script never saw the video play: send the log. |
| `mirror first draw: ok, canvas 1280x720, source stream 1920x1080 ready 4, picture yes (brightest 187, mean 90), path canvas, via video, on top: the video` | The first copy. `picture yes` means the copy has light in it. `picture no (black)` means WebKit drew the frame black, `no (empty)` that it drew nothing, `unreadable` that the video is from another origin and cannot be checked (it is shown unchecked). `on top:` names what is in front of the video's middle; `(painted)` after a name means the page has its own cover over the video. |
| `mirror first draw: ... picture no frame to copy yet` | Three seconds in and the video has no decoded frame (`ready` under 2 or size 0x0). |
| `mirror 1 picture: yes after 0.4 s via video, path canvas` | The copy is now shown over the video. |
| `mirror 1: black via video for 1.5 s: trying via bitmap` | The plain copy stayed black; a bitmap of the frame is tried. |
| `mirror 1 picture: none (black via video, black via bitmap): left hidden` | Neither way gave a picture. Nothing is laid over the video. This is the line that says WebKit will not hand this video's frames to a canvas. |
| `[WebXR] Video mirror check: the picture is in the snapshot (...)` | The app looked at its own picture of the page where the video is and found light. **This is the line that says it works.** |
| `[WebXR] Video mirror check: BLACK in the snapshot though the page has a picture (...): looking once more before changing the path` | The page has a picture but the app's snapshot is black there. One look can be wrong (a cut to black, a scroll): the page reports its next lit frame two seconds on and the app looks again. |
| `[WebXR] Video mirror check: BLACK in the snapshot though the page has a picture (...): twice now, switching to the image path` | Two looks in a row at this page found the canvas missing. The page now shows frames as JPEG images instead. Expect about four seconds of black before this. |
| `mirror path: image (...)`, then `mirror 1 image path: first image shown, 640x360 blob` | The image path is running. Expect a softer picture (640 wide). |
| `[WebXR] Video mirror: snapshots here leave the canvas out and show images; new tabs start on the image path for 7 days or until iOS is updated` | The app switched this page itself and then saw its images in a snapshot; it remembers that (`browser.videoMirrorImageSeen`) for new tabs, which skip the black seconds. It lapses after a week and with an iOS update, and is dropped at once by the next line. |
| `[WebXR] Video mirror: a canvas was seen in the snapshot; new tabs start on the canvas again` | A canvas copy was seen in a snapshot after all: what was remembered is forgotten. |
| `[WebXR] Video mirror check: BLACK in the snapshot on the image path too` | The snapshot is not showing page content where the video is at all. See the suspects below. |
| `[WebXR] Video mirror check: nothing to conclude (...)` | A dark frame, the video mostly out of view, or `covered by the page` (something solid of the page's is in front of the video's middle). The page reports again on a brighter frame. |
| `[WebXR] Video mirror check: the page changed before the look, nothing concluded` | The tab went to another address in the second between the page's report and the app's look. |
| `mirror 1: 14.8 copies/s, frame callbacks 29.9/s, timer 4.1/s, path canvas, shown, 1280x720` | Every fifteen seconds. `frame callbacks 0.0/s` means WebKit is not calling back for this video (it thinks it is out of sight) and the timer alone is drawing, about ten a second. |
| `video is protected (the page was asked for its key)`, `[WebXR] Video mirror: a protected video, notice shown` | Step 3, and certain: the video is not copied. |
| `video may be protected (it has keys and its copy has been black for 10 s)` | Inferred: players attach keys to clear video too. The notice shows, but the copy is kept and still watched, and is shown if a picture comes (a long dark opening). |
| `the page asked for Picture in Picture: refused` | The page tried to lift the video out of the page. |
| `mirror box corrected for a transformed ancestor: scale ...` | The copy was moved or scaled to sit on a video inside a transformed box. |
| `mirror 1 image path failed (...): back to the canvas` | The page's content policy refuses both blob and data images. |
| `(+N lines dropped)` | The page logged faster than fourteen lines at once, one more every second and a half. |
| `(+N page lines dropped)` | The app's own limit on lines a page can cause (forty at once, five a second), which holds whatever the page's scripts post. |

For the app's own player (steps 4 and 5), lines start `[Video]`:

| Line | Meaning |
| --- | --- |
| `[Video] Playing video 1920x1080, 34 s, hvc1 1920x1080 10-bit ITU_R_2100_HLG` | Opened; the track's codec, depth and transfer function. `a composition` marks an edited or slow-motion Photos video. `a stream, its format not known before it plays` is a video from the browser whose asset has no tracks to ask (HLS); `no video track` is a local file without one. The retry and failure lines add `presenting WxH`, the size the player says it is showing (0x0 when none). |
| `[Video] Playing 1920x1080` | The first picture arrived. With `after retry 1` or `after retry 2`, a retry is what produced it: say which. |
| `[Video] No picture from the player in 2 s (...): retry 1, the output attached again` | Sound and no picture for two seconds after the item was ready. |
| `[Video] No picture ... retry 2, asking for half-float RGBA` | Still none. If a picture comes now, its colours have not been checked. |
| `[Video] Still no picture after both retries (...)` | Send this line: it has the player's status and the format. |
| `[Video] No stereo frames from the spatial output in 2 s (...)` | A spatial video fell back to its flat base view. |
| `[Video] The item failed (...)` | The player refused the file; the error is in the line. |

## Suspects this build does not settle

- **The web view's veil.** The web view sits in the app's window under a veil at alpha 0.01
  (`Browser.swift`), so it is "on screen" but unseen. If WebKit treats a nearly transparent view's
  video layer as hidden, frame callbacks stop (the health line shows `frame callbacks 0.0/s`) and
  frames may not decode at all. It was left as it is: any other way of hiding the view changes
  how the app's window is composed and could not be checked without a phone. If steps 1 and 2 show
  `picture no (black)` or `no frame to copy yet` with sound playing, this is the next thing to try.
- **A cross-origin `file` video** (`picture unreadable`) can only use the canvas. If snapshots
  leave canvases out, it stays black; the bar's Afterglow button plays it in the app's player.
- **The WebGL copy** (a page's own VR or 360 player) now uses a software canvas with no black
  background, but is not checked for black and has no image path.
- **The browser's user agent** names iOS 26.0 on any phone. A video site may pick a player by it.
- **Cost.** A software canvas means a read-back of every copied frame (up to 1280 wide, about
  fifteen a second). Watch the `[Thermal]` and frame-rate lines with a video playing.

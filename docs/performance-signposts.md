# Performance timing markers

Silkwire marks a few moments with signposts in the Points of Interest track, so a recorded
session shows how long they took. Names are fixed strings. No message text, titles or file
paths are ever recorded. When nothing is recording, the calls are nearly free.

| Marker | What it times |
|---|---|
| Open library: decode | Reading the saved library when Staging starts |
| Save: validate library | Checking the library before a save |
| Save: encode library | Turning the whole library into bytes |
| Save: write library | Writing those bytes to disk |
| Save: main thread waits | How long the screen is frozen during a save that must finish first (send, switching rooms, quitting) |
| Send: save before dispatch | From pressing Send until the message is saved and can go to teammates |
| Room switch | Moving the live room to another conversation |
| Reply: first text arrived | The moment the first reply text for a message arrives (one marker per message) |

## Recording a session

1. Open Staging normally.
2. In Terminal: `xcrun xctrace record --template 'Time Profiler' --attach 'Silkwire Staging' --output ~/Desktop/silkwire.trace --time-limit 60s`
3. While it records: switch rooms, send a message and wait for the reply to start.
4. Read it as text: `xcrun xctrace triage ~/Desktop/silkwire.trace`, then `xcrun xctrace show` on the Points of Interest track.

Recording reads timings only. It does not change the library or the app.

# Hex Cloud privacy policy

Hex Cloud is a keyboard with cloud dictation. Its developer collects diagnostics, which you can turn off.

**Dictation.** When you dictate, Hex Cloud sends the recording straight from your iPhone to the service you picked, OpenRouter or Microsoft Azure Speech, using your own API key. That service's privacy policy covers what it does with the audio. Hex Cloud picks only OpenRouter models that keep no data. If the keyboard closes while you dictate, as when you scroll, it keeps recording for up to five minutes until you come back to it, with iOS's orange microphone dot on. The recording is deleted from your iPhone once transcribed, or after an hour if it can't be sent. If iOS shuts the keyboard down first, the keyboard transcribes the recording when it next opens, or deletes it if more than a day has passed.

**On your iPhone.** Your API keys, settings and typing data stay on your iPhone. Keys are kept in the iOS keychain.

**Diagnostics.** Settings › Privacy › Share diagnostics is on by default. At most every six hours, the keyboard reports when it ran, how much memory it used and was allowed, what kinds of memory that was, what it was doing at the time (opening, typing, dictating, showing emoji or the clipboard, or loading its typing model), whether its typing model is off, loaded or why it isn’t, and your iPhone’s total memory. It also reports how many times since it started it opened, began a dictation, loaded, used or unloaded its typing model, or was warned about low memory, and how many of its own parts, such as the keys and the emoji panel, it has made and still holds. It also reports how many dictation requests failed, by key (free or paid MAI, or OpenRouter) and error code. On iOS 27 and later, the app also shares Apple’s crash, CPU and memory-limit reports, with exception arguments and composed messages removed. These include technical details such as stack traces, system error descriptions, and the device’s region format. Reports include your iPhone model, iOS version, Hex Cloud build number, a random install ID, and when iOS last opened Hex in the background to collect crash reports. They never include what you type or say, your other Hex settings, or your keys. Turning sharing off stops new uploads and clears pending reports.

**Feedback.** If you send feedback from the app, the message and anything you choose to attach go to Anomaly's feedback inbox (Bellhop), the developer of the original Hex app.

**Contact.** ahalekelly@gmail.com

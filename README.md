# OnCall Alarm

Mac menu bar app that rings a continuous alarm when a WhatsApp message comes in from a group you're watching, like a dispatch or on call group. It keeps ringing until you hit Stop.

A normal notification sound is easy to sleep through. This one turns the volume up, pauses your music, says the group name out loud and can flash your lights.

It reads the macOS notification history on your own Mac and sends nothing anywhere. It only sees what WhatsApp puts in a notification.

Don't make it your only alert. Nothing rings while the Mac is off, asleep or logged out, so keep the group loud on your phone too.

## Requirements

- A Mac with Apple silicon and macOS 14 or later
- WhatsApp for Mac
- The Xcode Command Line Tools (`xcode-select --install`). Full Xcode isn't needed.

## Install

Have Claude do it with you (next section), or do it yourself and carry on at Setup:

```
git clone https://github.com/drikusdevelop/oncall-alarm.git
cd oncall-alarm
./build.sh --install  # build, install to /Applications and launch
```

## Install with Claude

Open Claude Code on the Mac that should ring and paste this:

```
Read https://github.com/drikusdevelop/oncall-alarm/blob/main/README.md, then follow "Guide for Claude" to install OnCall Alarm on this Mac and walk me through the setup.
```

### Guide for Claude

You're helping someone install an alarm they may rely on at night. Run the commands yourself, give the person one step at a time for the parts only they can do, and check each step before the next. Don't call it finished until step 7 passes.

1. Check the Mac. If something is missing, stop and explain it.
   - `uname -m` prints `arm64`
   - `sw_vers -productVersion` is 14 or later
   - `xcode-select -p` prints a path. If not, run `xcode-select --install` and let the person finish the dialog.
   - `/Applications/WhatsApp.app` exists, and the person is logged in to it
2. Download and install:
   ```
   git clone https://github.com/drikusdevelop/oncall-alarm.git
   cd oncall-alarm
   ./build.sh --test
   ./build.sh --install
   ```
   The tests should end with "All checks passed". A line about the real database needing Full Disk Access is fine.
3. Full Disk Access. Only the person can switch this on, so don't try to work around it. Explain that the app needs it to read WhatsApp's notifications, and that it covers all files on the Mac. Open the right page for them with `open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"`. They click +, pick OnCall Alarm in Applications, switch it on and choose Quit & Reopen. If the app only quits, run `open "/Applications/OnCall Alarm.app"`.
4. Have them check notifications: allowed for WhatsApp in System Settings > Notifications, message notifications and previews on in WhatsApp's own settings, and the group not muted.
5. Ask which WhatsApp group should ring. They click the bell in the menu bar, open Settings and add the name under "Groups to watch". Part of the name is enough.
6. Warn them that it will be loud, then have them click Test alarm and Stop alarm.
7. Check that it really works:
   - `pgrep -x OnCallAlarm` prints a number
   - The status in Settings says "Watching" and the group's name
   - A real message from someone else in the group makes it ring. If it doesn't, compare the name with the Recent list in Settings.
8. Tell them what stops it: the Mac being off, asleep, logged out or closed. The Setup section covers power and automatic updates. Their phone should stay the backup.

Good to know:

- Every rebuild breaks Full Disk Access. The person then has to remove the app from that list with − and add it again with +, because switching it off and on isn't enough. So don't rebuild a working install without a reason, and never right before someone goes on call.
- If Settings opens by itself when the app starts, it can't read notifications yet. Go back to step 3.
- Leave the lights out unless they ask. If they do, follow the Lights section. `lights.json` holds the key to their switch, so don't show the key in the chat and never commit the file.

## Setup

1. Full Disk Access: System Settings > Privacy & Security > Full Disk Access, click +, pick `/Applications/OnCall Alarm.app`, switch it on. Then use "Reopen app" in the settings window. macOS keeps notifications in a protected database, and this is the only way to read it.
2. macOS: System Settings > Notifications > WhatsApp, allow notifications.
3. WhatsApp: Settings > Notifications, keep message notifications and previews on, and don't mute the group.
4. Click the bell in the menu bar, open Settings and add the name of your group under "Groups to watch". Nothing rings until you do.
5. Click Test alarm to check the sound, then watch the Recent list when a real group message arrives to confirm the name matches.

Keep the Mac plugged in with the lid open. The app stops it from idling to sleep, so the screensaver and a locked screen are fine, but closing the lid still sleeps it.

On call nights, switch off installing macOS updates automatically (System Settings > General > Software Update, the ⓘ next to Automatic Updates). An overnight update restarts the Mac, and with FileVault on it waits at the login screen, so nothing runs until you log in.

## Settings

- Groups: any part of the group name, not case sensitive. Each group gets its own tone (system sounds or any audio file).
- Volume: optionally turns the Mac's volume up while ringing and puts it back afterwards.
- Media: pauses music or video playing in other apps (Music, Spotify, YouTube in the browser) when the alarm starts. It stays paused after you stop the alarm.
- Speech: optionally says the group name every 12 seconds.
- Lights: optionally flashes your lights while ringing. See below.
- Reopen WhatsApp if it quits.
- Open at login: on by default, so after a restart it starts again (and reopens WhatsApp) as soon as you log in. Only the copy in `/Applications` registers itself.

## Lights

The app can flash lights on a Tuya or Smart Life wall switch while it rings. They go back to how they were when you stop the alarm. After 5 minutes of flashing they stay on instead, to spare the switch.

It talks to the switch directly over your home network, using version 3.4 of the local Tuya protocol. Other versions aren't supported. The switch has to answer and prove it has the right key, which only happens at home. Anywhere else the alarm just rings.

1. Get the switch's address, version and local key. The wizard in [tinytuya](https://github.com/jasonacox/tinytuya) does this.
2. Copy `lights.example.json` to `lights.json` and fill it in. `channels` is the channel number on the switch and what you call that light.
3. Run `./build.sh --install`, which copies it to `~/Library/Application Support/OnCall Alarm/`.
4. When macOS asks whether OnCall Alarm may find devices on your local network, click Allow. Settings should then say "Light switch found".

Keep `lights.json` private, because anyone on your network who has the key can control the switch. Git ignores it. Without it the app leaves lights out completely. If the lights setting doesn't show up, check that the key is exactly 16 characters.

The app never looks at your Wi-Fi name or location.

If the switch isn't found while you're at home, the router probably gave it a new address. Update `address` and install again. Reserving the address in the router prevents that. Pairing the switch again changes its key.

## Building

```
./build.sh            # build only
./build.sh --test     # tests against a fake notification database and a fake light switch
./build.sh --install  # build, install to /Applications and launch
```

The app is signed locally (no developer certificate), so after a rebuild macOS stops honouring Full Disk Access. If the status says it needs access again, select OnCall Alarm in Full Disk Access, remove it with −, then add `/Applications/OnCall Alarm.app` again with +. Switching it off and on isn't enough, because macOS keeps the old build's signature on the entry.

The build happens in `~/Library/Caches/OnCall Alarm build`, because iCloud interferes with signing if the project is in a synced folder.

The notification database and the framework used to pause media are both private parts of macOS, so an update can break either one. If the app can't read notifications it says so in its status.

## Credits

The Tuya message format was worked out with the help of [tinytuya](https://github.com/jasonacox/tinytuya).

This project isn't affiliated with WhatsApp, Tuya or Apple.

## License

[MIT](LICENSE)

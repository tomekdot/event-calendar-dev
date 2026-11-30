Custom moon phase sounds
========================

Enable "Phase-specific Sounds" in Openplanet -> Settings -> Plugins -> Event
Calendar. "Play Sounds" must also be on.

Two ways to supply a sound for a phase:

1. Settings (works for any file path)
   Under Notifications, each phase has its own path setting:
     New Moon sound, First Quarter sound, Full Moon sound,
     Last Quarter sound, Intermediate phase sound
   Enter a path relative to the plugin folder or an absolute path.

2. Drop a file in this folder (no settings edit)
     new-moon.wav        New Moon
     first-quarter.wav   First Quarter
     full-moon.wav       Full Moon
     last-quarter.wav    Last Quarter
     intermediate.wav    Any other phase

If a file is missing, that phase uses moon-notification.wav. The generic sound
is also used when "Phase-specific Sounds" is off. Set "Sound Gain" for volume.

About .op files
===============
An .op file is the distributable plugin package: a ZIP archive with info.toml
and the Source folder. It is what players install. When the plugin is installed
as a plain folder in Plugins/event-calendar-dev, Openplanet reads the files
directly, so editing a WAV here works immediately (reload the plugin once).
If you install from event-calendar-dev.op instead, unpack the .op, replace the
WAV in assets/sounds/, and repack - files inside the .op are not read live.

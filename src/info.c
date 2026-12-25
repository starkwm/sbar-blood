// Embeds Info.plist: Blood does not allow the linker's -sectcreate flag.
__attribute__((used, section("__TEXT,__info_plist"))) static const char info_plist[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
    "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
    "<plist version=\"1.0\"><dict>\n"
    "<key>CFBundleIdentifier</key><string>dev.starkwm.sbar-blood</string>\n"
    "<key>CFBundleName</key><string>sbar</string>\n"
    "<key>NSAppleEventsUsageDescription</key>"
    "<string>sbar reads the unread inbox count from Mail to display it in your bar.</string>\n"
    "<key>NSCalendarsFullAccessUsageDescription</key>"
    "<string>sbar reads your upcoming calendar events to display them in your bar.</string>\n"
    "<key>NSRemindersFullAccessUsageDescription</key>"
    "<string>sbar reads your reminders to display due counts and task details. It never edits your reminders.</string>\n"
    "<key>NSBluetoothAlwaysUsageDescription</key>"
    "<string>sbar shows Bluetooth power status and the names of connected devices in your bar.</string>\n"
    "</dict></plist>\n";

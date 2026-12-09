//! macOS glue the GTK API does not cover: AppKit notifications, defaults and
//! appearance, reached through CoreFoundation (toll-free bridged with
//! Foundation) and the Objective-C runtime, and the app bundle's environment.
//! Only referenced on macOS.

const std = @import("std");

pub const CFStringRef = *const opaque {};
const CFTypeRef = *const anyopaque;
pub const Center = *opaque {};

/// `CFNotificationCallback`.
pub const NotificationCallback = *const fn (?Center, ?*anyopaque, ?CFStringRef, ?*const anyopaque, ?*const anyopaque) callconv(.c) void;

extern fn CFNotificationCenterGetLocalCenter() Center;
extern fn CFNotificationCenterAddObserver(Center, ?*const anyopaque, NotificationCallback, ?CFStringRef, ?*const anyopaque, c_long) void;
extern fn CFNotificationCenterRemoveEveryObserver(Center, ?*const anyopaque) void;
extern fn CFStringCreateWithCString(?*const anyopaque, [*:0]const u8, u32) ?CFStringRef;
extern fn CFDictionaryCreate(?*const anyopaque, [*]const CFTypeRef, [*]const CFTypeRef, c_long, *const anyopaque, *const anyopaque) ?CFTypeRef;
extern fn CFArrayCreate(?*const anyopaque, [*]const CFTypeRef, c_long, *const anyopaque) ?CFTypeRef;
extern fn CFEqual(CFTypeRef, CFTypeRef) u8;
extern fn CFDataCreate(?*const anyopaque, [*]const u8, c_long) ?CFTypeRef;
extern fn CFRelease(CFTypeRef) void;
extern const kCFBooleanTrue: CFTypeRef;
extern const kCFTypeDictionaryKeyCallBacks: opaque {};
extern const kCFTypeDictionaryValueCallBacks: opaque {};
extern const kCFTypeArrayCallBacks: opaque {};

extern fn objc_getClass([*:0]const u8) ?*anyopaque;
extern fn sel_registerName([*:0]const u8) ?*anyopaque;
extern fn objc_msgSend() void;
extern fn objc_allocateClassPair(?*anyopaque, [*:0]const u8, usize) ?*anyopaque;
extern fn objc_registerClassPair(?*anyopaque) void;
extern fn class_addMethod(?*anyopaque, ?*anyopaque, *const anyopaque, [*:0]const u8) u8;
extern fn objc_autoreleasePoolPush() ?*anyopaque;
extern fn objc_autoreleasePoolPop(?*anyopaque) void;

/// An Objective-C object or class.
const Id = ?*const anyopaque;

/// `objc_msgSend` cast to the signature of the method it calls.
fn send(comptime Fn: type) Fn {
    return @ptrCast(&objc_msgSend);
}

const SendNone = *const fn (Id, Id) callconv(.c) Id;
const SendOne = *const fn (Id, Id, Id) callconv(.c) Id;

extern "c" fn setenv([*:0]const u8, [*:0]const u8, c_int) c_int;
extern "c" fn getenv([*:0]const u8) ?[*:0]const u8;

const utf8: u32 = 0x08000100;
/// `CFNotificationSuspensionBehaviorDeliverImmediately`.
const deliver_immediately: c_long = 4;

fn string(text: [*:0]const u8) ?CFStringRef {
    return CFStringCreateWithCString(null, text, utf8);
}

/// Calls `callback(…, observer, …)` whenever AppKit posts the notification
/// `name` (an `NSNotificationName`, e.g. `NSMenuDidBeginTrackingNotification`).
/// `CFNotificationCenterGetLocalCenter` is the centre `NSNotificationCenter`
/// posts to.
pub fn observe(name: [*:0]const u8, observer: *anyopaque, callback: NotificationCallback) void {
    const cf_name = string(name) orelse return;
    defer CFRelease(cf_name);
    CFNotificationCenterAddObserver(CFNotificationCenterGetLocalCenter(), observer, callback, cf_name, null, deliver_immediately);
}

pub fn stopObserving(observer: *anyopaque) void {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetLocalCenter(), observer);
}

/// AppKit appends Dictation and the Emoji & Symbols palette to a menu titled
/// "Edit", and with GTK's menu model it does so several times over (two
/// Dictation and three Emoji items in one menu). Switching both off in the
/// volatile registration domain of `NSUserDefaults` keeps the Edit menu to
/// the configured entries; GTK's text widgets have their own emoji chooser.
/// Must run before GTK builds the menu bar.
pub fn suppressEditMenuExtras() void {
    const keys = [_]?CFStringRef{ string("NSDisabledDictationMenuItem"), string("NSDisabledCharacterPaletteMenuItem") };
    defer for (keys) |key| if (key) |k| CFRelease(k);
    var key_refs: [keys.len]CFTypeRef = undefined;
    for (keys, &key_refs) |key, *ref| ref.* = key orelse return;
    const values = [_]CFTypeRef{ kCFBooleanTrue, kCFBooleanTrue };
    const defaults = CFDictionaryCreate(null, &key_refs, &values, keys.len, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse return;
    defer CFRelease(defaults);

    const user_defaults = send(SendNone)(objc_getClass("NSUserDefaults"), sel_registerName("standardUserDefaults")) orelse return;
    _ = send(SendOne)(user_defaults, sel_registerName("registerDefaults:"), defaults);
}

fn sharedApplication() Id {
    return send(SendNone)(objc_getClass("NSApplication"), sel_registerName("sharedApplication"));
}

/// The app icon (`bubblesub-icon-256.png` on a plate of the macOS icon
/// grid); pack/macos/build-app.sh turns it into the bundle's `.icns`.
const app_icon_png = @embedFile("assets/bubblesub-icon-macos.png");

/// Gives an editor started outside the app bundle (a development build) the
/// app icon in the Dock and the app switcher, which macOS otherwise draws as
/// a folder. Inside the bundle its `.icns` is the icon already.
pub fn setDockIconOutsideBundle() void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    const bundle = send(SendNone)(objc_getClass("NSBundle"), sel_registerName("mainBundle"));
    if (send(SendNone)(bundle, sel_registerName("bundleIdentifier")) != null) return;
    const data = CFDataCreate(null, app_icon_png.ptr, app_icon_png.len) orelse return;
    defer CFRelease(data);
    const allocated = send(SendNone)(objc_getClass("NSImage"), sel_registerName("alloc"));
    const image = send(SendOne)(allocated, sel_registerName("initWithData:"), data) orelse return;
    defer _ = send(SendNone)(image, sel_registerName("release"));
    _ = send(SendOne)(sharedApplication(), sel_registerName("setApplicationIconImage:"), image);
}

const aqua_name = "NSAppearanceNameAqua";
const dark_aqua_name = "NSAppearanceNameDarkAqua";

/// `NSApp.appearance`: Dark Aqua or Aqua, or the system's for null. GTK
/// draws its widgets itself; this is what macOS draws for the application:
/// the window frames, the menu bar's menus and the system dialogs.
pub fn setAppearance(dark: ?bool) void {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    const app = sharedApplication() orelse return;
    var appearance: Id = null;
    if (dark) |is_dark| {
        const name = string(if (is_dark) dark_aqua_name else aqua_name) orelse return;
        defer CFRelease(name);
        appearance = send(SendOne)(objc_getClass("NSAppearance"), sel_registerName("appearanceNamed:"), name);
    }
    _ = send(SendOne)(app, sel_registerName("setAppearance:"), appearance);
}

/// Whether the application's effective appearance is the dark one (Dark
/// Mode, the dark half of Auto, or a dark `setAppearance`).
pub fn prefersDark() bool {
    const pool = objc_autoreleasePoolPush();
    defer objc_autoreleasePoolPop(pool);
    const app = sharedApplication() orelse return false;
    const appearance = send(SendNone)(app, sel_registerName("effectiveAppearance")) orelse return false;
    const aqua = string(aqua_name) orelse return false;
    defer CFRelease(aqua);
    const dark_aqua = string(dark_aqua_name) orelse return false;
    defer CFRelease(dark_aqua);
    const candidates = [_]CFTypeRef{ aqua, dark_aqua };
    const names = CFArrayCreate(null, &candidates, candidates.len, &kCFTypeArrayCallBacks) orelse return false;
    defer CFRelease(names);
    const best = send(SendOne)(appearance, sel_registerName("bestMatchFromAppearancesWithNames:"), names) orelse return false;
    return CFEqual(best, dark_aqua) != 0;
}

/// Calls `callback` whenever `NSApp.effectiveAppearance` changes: the user
/// switched the system appearance (or Auto did), or `setAppearance` ran. The
/// observer is an `NSObject` subclass registered at run time whose
/// key-value-observing method calls `callback`.
pub fn observeAppearance(callback: *const fn () callconv(.c) void) void {
    appearance_callback = callback;
    if (appearance_observer != null) return;
    const class = objc_getClass(observer_class) orelse blk: {
        const new = objc_allocateClassPair(objc_getClass("NSObject"), observer_class, 0) orelse return;
        _ = class_addMethod(new, sel_registerName("observeValueForKeyPath:ofObject:change:context:"), @ptrCast(&observeValue), "v@:@@@^v");
        objc_registerClassPair(new);
        break :blk new;
    };
    const allocated = send(SendNone)(class, sel_registerName("alloc"));
    const observer = send(SendNone)(allocated, sel_registerName("init")) orelse return;
    const app = sharedApplication() orelse return;
    const key = string("effectiveAppearance") orelse return;
    defer CFRelease(key);
    const AddObserver = *const fn (Id, Id, Id, Id, c_ulong, ?*anyopaque) callconv(.c) void;
    send(AddObserver)(app, sel_registerName("addObserver:forKeyPath:options:context:"), observer, key, 0, null);
    appearance_observer = observer;
}

pub fn stopObservingAppearance() void {
    appearance_callback = null;
    const observer = appearance_observer orelse return;
    appearance_observer = null;
    const app = sharedApplication() orelse return;
    const key = string("effectiveAppearance") orelse return;
    defer CFRelease(key);
    const RemoveObserver = *const fn (Id, Id, Id, Id) callconv(.c) void;
    send(RemoveObserver)(app, sel_registerName("removeObserver:forKeyPath:"), observer, key);
    _ = send(SendNone)(observer, sel_registerName("release"));
}

const observer_class = "BubblesubAppearanceObserver";
var appearance_callback: ?*const fn () callconv(.c) void = null;
var appearance_observer: Id = null;

/// `-observeValueForKeyPath:ofObject:change:context:`.
fn observeValue(_: Id, _: Id, _: Id, _: Id, _: Id, _: ?*anyopaque) callconv(.c) void {
    if (appearance_callback) |callback| callback();
}

/// In the app bundle (`bubblesub.app/Contents/MacOS/bubblesub`, see
/// pack/macos/build-app.sh) `Contents/Resources` is laid out like an install
/// prefix: the libraries are in `lib`, where enchant also finds its
/// providers, but GLib, GTK and aspell look for their data under the
/// Homebrew prefix they were built for. Points them at the bundle instead:
/// the GSettings schemas GTK refuses to start without, the Adwaita icons and
/// aspell's English dictionaries. Must run before GLib starts; outside a
/// bundle it does nothing.
pub fn useAppBundle(gpa: std.mem.Allocator, io: std.Io) void {
    const exe_dir = std.process.executableDirPathAlloc(io, gpa) catch return;
    defer gpa.free(exe_dir);
    if (!std.mem.endsWith(u8, exe_dir, ".app/Contents/MacOS")) return;
    const resources = std.fmt.allocPrint(gpa, "{s}/Resources", .{exe_dir[0 .. exe_dir.len - "/MacOS".len]}) catch return;
    defer gpa.free(resources);

    setenvf(gpa, "GSETTINGS_SCHEMA_DIR", "{s}/share/glib-2.0/schemas", .{resources});
    // The bundle's directories first; what the user set stays in effect
    // (aspell: later entries win).
    if (getenv("XDG_DATA_DIRS")) |dirs|
        setenvf(gpa, "XDG_DATA_DIRS", "{s}/share:{s}", .{ resources, dirs })
    else
        setenvf(gpa, "XDG_DATA_DIRS", "{s}/share", .{resources});
    const aspell = "data-dir {0s}/lib/aspell-0.60;dict-dir {0s}/lib/aspell-0.60";
    if (getenv("ASPELL_CONF")) |conf|
        setenvf(gpa, "ASPELL_CONF", aspell ++ ";{1s}", .{ resources, conf })
    else
        setenvf(gpa, "ASPELL_CONF", aspell, .{resources});
}

fn setenvf(gpa: std.mem.Allocator, name: [*:0]const u8, comptime format: []const u8, args: anytype) void {
    const value = std.fmt.allocPrintSentinel(gpa, format, args, 0) catch return;
    defer gpa.free(value);
    _ = setenv(name, value, 1);
}

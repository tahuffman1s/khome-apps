--[[
Puts the Kindle's web engine where khome wants it on the screen. Run by KOReader's
LuaJIT as a little program of its own (so nothing that goes wrong here can touch khome):

    luajit kindle_x.lua place <x> <y> <width> <height>   take the window, and put it there
    luajit kindle_x.lua hide                             off the screen
    luajit kindle_x.lua show                             back on it (the page is drawn again)

The engine opens one window, and the Kindle's window manager stretches every window it
looks after over the whole screen. "place" takes the window out of its hands (X calls
this override-redirect), which leaves room for khome's own bars above and below.
Exit code 0 when the window was found.
--]]
local ffi = require("ffi")

ffi.cdef[[
typedef unsigned long Window;
typedef struct _XDisplay Display;
typedef struct { char *res_name; char *res_class; } XClassHint;
typedef struct {
    unsigned long background_pixmap, background_pixel, border_pixmap, border_pixel;
    int bit_gravity, win_gravity, backing_store;
    unsigned long backing_planes, backing_pixel;
    int save_under;
    long event_mask, do_not_propagate_mask;
    int override_redirect;
    unsigned long colormap, cursor;
} XSetWindowAttributes;
Display *XOpenDisplay(const char *name);
int XCloseDisplay(Display *display);
Window XDefaultRootWindow(Display *display);
int XQueryTree(Display *display, Window w, Window *root, Window *parent, Window **children, unsigned int *n);
int XGetClassHint(Display *display, Window w, XClassHint *hint);
int XMoveResizeWindow(Display *display, Window w, int x, int y, unsigned int width, unsigned int height);
int XChangeWindowAttributes(Display *display, Window w, unsigned long mask, XSetWindowAttributes *attributes);
int XUnmapWindow(Display *display, Window w);
int XMapRaised(Display *display, Window w);
int XSync(Display *display, int discard);
int XFree(void *data);
int usleep(unsigned int usec);
]]

local CW_OVERRIDE_REDIRECT = 512
local action = arg[1]

local X = ffi.load("X11")
local display = X.XOpenDisplay(os.getenv("DISPLAY") or ":0")
if display == nil then os.exit(2) end

-- The engine's window: the one whose program calls itself kindle_browser.
local function find()
    local root = X.XDefaultRootWindow(display)
    local r, p = ffi.new("Window[1]"), ffi.new("Window[1]")
    local kids, n = ffi.new("Window *[1]"), ffi.new("unsigned int[1]")
    if X.XQueryTree(display, root, r, p, kids, n) == 0 then return nil end
    local found
    for i = 0, n[0] - 1 do
        local hint = ffi.new("XClassHint")
        if X.XGetClassHint(display, kids[0][i], hint) ~= 0 then
            if hint.res_name ~= nil and ffi.string(hint.res_name):find("kindle_browser", 1, true) then
                found = kids[0][i]
            end
            if hint.res_name ~= nil then X.XFree(hint.res_name) end
            if hint.res_class ~= nil then X.XFree(hint.res_class) end
        end
        if found then break end
    end
    if kids[0] ~= nil then X.XFree(kids[0]) end
    return found
end

local window
-- It may only just have been started: give its window a moment to appear.
for _try = 1, (action == "place" and 30 or 1) do
    window = find()
    if window then break end
    ffi.C.usleep(100000)
end
if not window then
    X.XCloseDisplay(display)
    os.exit(1)
end

if action == "place" then
    local x, y, w, h = tonumber(arg[2]), tonumber(arg[3]), tonumber(arg[4]), tonumber(arg[5])
    if not (x and y and w and h) or w < 1 or h < 1 then os.exit(2) end
    local attributes = ffi.new("XSetWindowAttributes")
    attributes.override_redirect = 1
    -- The window manager only lets go of a window that is put on the screen anew.
    X.XUnmapWindow(display, window)
    X.XSync(display, 0)
    X.XChangeWindowAttributes(display, window, CW_OVERRIDE_REDIRECT, attributes)
    X.XMoveResizeWindow(display, window, x, y, w, h)
    X.XMapRaised(display, window)
elseif action == "hide" then
    X.XUnmapWindow(display, window)
elseif action == "show" then
    X.XMapRaised(display, window)
else
    os.exit(2)
end
X.XSync(display, 0)
X.XCloseDisplay(display)
os.exit(0)

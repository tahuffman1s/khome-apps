--[[
Starts the PocketBook's own web engine (Qt WebEngine, which is Chromium) with an
interface of ours, Browser.qml. Run by KOReader's LuaJIT as a program of its own:

    luajit host.lua <folder of this file> <config.json> <flags.txt>

The firmware ships the engine and Qt's libraries but nothing that runs a QML file, and
there is no compiler for the device at hand: the half-dozen C++ calls that start a Qt
program are made straight from here, by their names in the libraries (Qt 5.12, ARM).
flags.txt holds one switch for the engine per line (main.lua writes it).
--]]
local ffi = require("ffi")

ffi.cdef[[
int setenv(const char *name, const char *value, int overwrite);
/* QGuiApplication::QGuiApplication(int &argc, char **argv, int flags) */
void _ZN15QGuiApplicationC1ERiPPci(void *self, int *argc, char **argv, int flags);
/* QtWebEngine::initialize() */
void _ZN11QtWebEngine10initializeEv(void);
/* QString QString::fromUtf8_helper(const char *, int): the result is written to `out` */
void _ZN7QString15fromUtf8_helperEPKci(void *out, const char *text, int size);
/* QQmlApplicationEngine::QQmlApplicationEngine(const QString &file, QObject *parent) */
void _ZN21QQmlApplicationEngineC1ERK7QStringP7QObject(void *self, void *file, void *parent);
/* QGuiApplication::exec() */
int _ZN15QGuiApplication4execEv(void);
/* inkview */
int PanelHeight(void);
void SetPanelType(int type);
]]

local dir, config, flags_file = arg[1], arg[2], arg[3]
assert(dir and config, "usage: host.lua <folder> <config.json> [flags.txt]")

ffi.C.setenv("QT_QPA_PLATFORM", "pocketbook2", 0)
-- Browser.qml reads its settings and writes what happened (pages opened, bookmarks) as files.
ffi.C.setenv("QML_XHR_ALLOW_FILE_READ", "1", 1)
ffi.C.setenv("QML_XHR_ALLOW_FILE_WRITE", "1", 1)

local args = { "khome-browser" }
local f = flags_file and io.open(flags_file, "r")
if f then
    for line in f:lines() do
        if line ~= "" then args[#args + 1] = line end
    end
    f:close()
end
args[#args + 1] = "khome-config=" .. config
-- Filled in once the screen is open (Qt reads the arguments when Browser.qml asks).
local PANEL_SLOT = "khome-panel=0     "
args[#args + 1] = PANEL_SLOT

local Core = ffi.load("Qt5Core", true)
local Gui = ffi.load("Qt5Gui", true)
local Qml = ffi.load("Qt5Qml", true)
ffi.load("Qt5Quick", true)
local Web = ffi.load("Qt5WebEngine", true)

-- Qt keeps argc and argv for as long as the program runs: they are never collected
-- because this function never returns.
local argc = ffi.new("int[1]", #args)
local argv = ffi.new("char *[?]", #args + 2)
local keep = {}
for i, a in ipairs(args) do
    keep[i] = ffi.new("char[?]", #a + 1, a)
    argv[i - 1] = keep[i]
end

local app = ffi.new("char[512]")           -- room for a QGuiApplication
Gui._ZN15QGuiApplicationC1ERiPPci(app, argc, argv, 0x050c04)
Web._ZN11QtWebEngine10initializeEv()

-- No PocketBook interface: the firmware's status bar (and the panel that pulls down
-- from it) is switched off for this program, as KOReader does for itself. If that
-- can't be done, Browser.qml is told how much room the bar takes instead.
local ok, panel = pcall(function()
    local inkview = ffi.load("inkview")
    inkview.SetPanelType(0)
    return inkview.PanelHeight()
end)
if ok and panel and panel > 0 and panel < 1000 then
    ffi.copy(keep[#keep], "khome-panel=" .. tonumber(panel))
end

local qml = dir .. "/Browser.qml"
local path = ffi.new("void *[1]")          -- a QString is one pointer
Core._ZN7QString15fromUtf8_helperEPKci(path, qml, #qml)
local engine = ffi.new("char[512]")        -- room for a QQmlApplicationEngine
Qml._ZN21QQmlApplicationEngineC1ERK7QStringP7QObject(engine, path, nil)

os.exit(Gui._ZN15QGuiApplication4execEv())

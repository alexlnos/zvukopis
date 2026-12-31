"""Optional StatusNotifierItem and DBusMenu for the live GTK recorder."""
import dbus
import dbus.service
from gi.repository import GLib

ITEM = "org.kde.StatusNotifierItem"
WATCHER = "org.kde.StatusNotifierWatcher"
MENU = "com.canonical.dbusmenu"
PROPS = "org.freedesktop.DBus.Properties"


class Properties(dbus.service.Object):
    @dbus.service.method(PROPS, in_signature="ss", out_signature="v")
    def Get(self, interface, name):
        return self.GetAll(interface)[name]

    @dbus.service.method(PROPS, in_signature="s", out_signature="a{sv}")
    def GetAll(self, interface):
        return self.properties() if interface in (self.interface, "") else {}


class Menu(Properties):
    interface = MENU

    def __init__(self, bus):
        super().__init__(bus, "/Menu")
        self.rows = {}
        self.revision = 0

    def properties(self):
        return {"Version": dbus.UInt32(3), "TextDirection": "ltr", "Status": "normal",
                "IconThemePath": dbus.Array([], signature="s")}

    def update(self, rows):
        self.rows = rows
        self.revision += 1
        self.LayoutUpdated(self.revision, 0)

    @dbus.service.signal(MENU, signature="ui")
    def LayoutUpdated(self, revision, parent):
        pass

    def props(self, index, names):
        values = {"children-display": "submenu"} if index == 0 else {"label": self.rows[index][0]}
        return {k: v for k, v in values.items() if not names or k in names}

    @dbus.service.method(MENU, in_signature="iias", out_signature="u(ia{sv}av)")
    def GetLayout(self, parent, depth, names):
        children = []
        if not parent and depth != 0:
            children = [dbus.Struct((dbus.Int32(i), dbus.Dictionary(self.props(i, names), signature="sv"),
                                     dbus.Array([], signature="v")), signature="ia{sv}av")
                        for i in self.rows]
        return self.revision, (parent, self.props(parent, names), children)

    @dbus.service.method(MENU, in_signature="aias", out_signature="a(ia{sv})")
    def GetGroupProperties(self, ids, names):
        return [(i, self.props(i, names)) for i in (ids or self.rows) if not i or i in self.rows]

    @dbus.service.method(MENU, in_signature="i", out_signature="b")
    def AboutToShow(self, index):
        return False

    @dbus.service.method(MENU, in_signature="ai", out_signature="aiai")
    def AboutToShowGroup(self, ids):
        return [], []

    @dbus.service.method(MENU, in_signature="isvu", out_signature="")
    def Event(self, index, event, data, timestamp):
        if event == "clicked" and index in self.rows:
            GLib.idle_add(self.rows[index][1])

    @dbus.service.method(MENU, in_signature="a(isvu)", out_signature="ai")
    def EventGroup(self, events):
        for event in events:
            self.Event(*event)
        return []


class Tray(Properties):
    interface = ITEM

    def __init__(self, restore, title, availability=None):
        self.availability = availability
        self.owner = None
        self.bus = dbus.SessionBus()
        super().__init__(self.bus, "/StatusNotifierItem")
        self.menu = Menu(self.bus)
        self.restore = restore
        self.title = title
        self.paused = False
        self.closed = False
        self.watch = self.bus.watch_name_owner(WATCHER, self.register)

    def register(self, owner):
        self.owner = owner
        if not self.closed and self.availability:
            self.availability(False)
        if not owner or self.closed:
            return
        watcher = self.bus.get_object(WATCHER, "/StatusNotifierWatcher", introspect=False)
        watcher.RegisterStatusNotifierItem("/StatusNotifierItem", dbus_interface=WATCHER,
                                           signature="s", reply_handler=lambda: self.registered(owner),
                                           error_handler=lambda _: None, timeout=3)

    def registered(self, owner):
        if not self.closed and self.owner == owner and self.availability:
            self.availability(True)

    def properties(self):
        icon = "media-playback-pause-symbolic" if self.paused else "media-record-symbolic"
        if self.availability:
            icon = "audio-x-generic-symbolic"
        return {"Category": "ApplicationStatus", "Id": "zvukopis" if self.availability else "zvukopis-recording",
                "Title": self.title, "Status": "Active", "WindowId": dbus.UInt32(0),
                "IconName": icon, "ItemIsMenu": True, "Menu": dbus.ObjectPath("/Menu"),
                "ToolTip": dbus.Struct((icon, dbus.Array([], signature="(iiay)"), self.title, ""),
                                       signature="sa(iiay)ss")}

    @dbus.service.signal(ITEM)
    def NewIcon(self):
        pass

    @dbus.service.signal(ITEM)
    def NewToolTip(self):
        pass

    def update(self, rows, paused, title):
        self.paused, self.title = paused, title
        self.menu.update(rows)
        self.NewIcon()
        self.NewToolTip()

    @dbus.service.method(ITEM, in_signature="ii", out_signature="")
    def Activate(self, x, y):
        GLib.idle_add(self.restore)

    @dbus.service.method(ITEM, in_signature="ii", out_signature="")
    def ContextMenu(self, x, y):
        self.Activate(x, y)

    @dbus.service.method(ITEM, in_signature="ii", out_signature="")
    def SecondaryActivate(self, x, y):
        self.Activate(x, y)

    def close(self):
        self.closed = True
        self.watch.cancel()
        self.menu.rows.clear()
        self.menu.remove_from_connection()
        self.remove_from_connection()

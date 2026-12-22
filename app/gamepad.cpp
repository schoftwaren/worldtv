#include "gamepad.h"

#ifdef WORLDTV_NO_SDL
// Android: no SDL2 in the NDK; touch drives the UI. The stub keeps
// gamepad.h's ABI so main.cpp compiles unchanged.
Gamepad &Gamepad::instance()
{
    static Gamepad s;
    return s;
}

Gamepad::Gamepad(QObject *parent) : QObject(parent) {}
Gamepad::~Gamepad() = default;

bool Gamepad::start()
{
    m_sdlReady = false;
    return false;
}

void Gamepad::pump() {}
#endif // WORLDTV_NO_SDL

#ifndef WORLDTV_NO_SDL
#include <SDL.h>
#include <cstdio>

#include <QGuiApplication>
#include <QKeyEvent>
#include <QMetaObject>
#include <QQuickItem>
#include <QQuickWindow>
#include <QWindow>

#include "appsettings.h"

Gamepad &Gamepad::instance()
{
    static Gamepad s;
    return s;
}

Gamepad::Gamepad(QObject *parent) : QObject(parent) {}

Gamepad::~Gamepad()
{
    if (m_controller)
        SDL_GameControllerClose(m_controller);
    if (m_sdlReady)
        SDL_Quit();
}

bool Gamepad::start()
{
    if (m_sdlReady)
        return true;
    if (SDL_InitSubSystem(SDL_INIT_GAMECONTROLLER | SDL_INIT_EVENTS) != 0) {
        // Not fatal: keyboard still drives everything.
        std::fprintf(stderr, "[PADPROBE] SDL_Init FAILED: %s\n",
                     SDL_GetError());
        return false;
    }
    m_sdlReady = true;
    std::fprintf(stderr, "[PADPROBE] SDL ready, joysticks=%d\n",
                 SDL_NumJoysticks());

    for (int i = 0; i < SDL_NumJoysticks(); ++i) {
        if (SDL_IsGameController(i)) {
            openController(i);
            break;
        }
    }
    return m_controller != nullptr;
}

void Gamepad::openController(int deviceIndex)
{
    SDL_GameController *c = SDL_GameControllerOpen(deviceIndex);
    if (!c) {
        std::fprintf(stderr, "[PAD] open FAILED idx=%d: %s\n",
                     deviceIndex, SDL_GetError());
        return;
    }
    // Last one wins: virtual HID impostors (and second pads) arrive as
    // DEVICEADDED too; the pad the user plugged in LAST is the one they
    // want. Closing the old handle also drops a dead Bluetooth link.
    if (m_controller && m_controller != c)
        SDL_GameControllerClose(m_controller);
    m_controller = c;
    const char *n = SDL_GameControllerName(m_controller);
    m_name = n ? QString::fromUtf8(n) : QStringLiteral("gamepad");
    SDL_Joystick *joy = SDL_GameControllerGetJoystick(m_controller);
    char guid[64];
    SDL_JoystickGetGUIDString(SDL_JoystickGetGUID(joy), guid,
                              int(sizeof(guid)));
    std::fprintf(stderr,
                 "[PAD] opened idx=%d name=\"%s\" guid=%s axes=%d buttons=%d\n",
                 deviceIndex, qPrintable(m_name), guid,
                 SDL_JoystickNumAxes(joy), SDL_JoystickNumButtons(joy));
    AppSettings::instance().setGamepadInfo(true, m_name);
    emit connectedChanged();
}

void Gamepad::closeController()
{
    if (m_controller) {
        SDL_GameControllerClose(m_controller);
        m_controller = nullptr;
        m_name.clear();
        AppSettings::instance().setGamepadInfo(false, QString());
        emit connectedChanged();
    }
}

void Gamepad::emitKey(Qt::Key key, bool pressed)
{
    // TEMP DIAGNOSTIC (pad delivery trace): proves the SDL->Qt handoff and
    // names the exact object each key lands on. A starts playback (works),
    // arrows allegedly don't — this line splits "SDL never sent it" from
    // "Qt got it but the target was wrong". Remove once arrows navigate.
    if (pressed) {
        const char *kn = key == Qt::Key_Left       ? "Left"
                         : key == Qt::Key_Right      ? "Right"
                         : key == Qt::Key_Up         ? "Up"
                         : key == Qt::Key_Down       ? "Down"
                         : key == Qt::Key_Return     ? "Return"
                         : key == Qt::Key_Escape     ? "Esc"
                         : key == Qt::Key_F          ? "F"
                         : key == Qt::Key_Space      ? "Space"
                         : key == Qt::Key_M          ? "Mute"
                         : key == Qt::Key_R          ? "Retry"
                         : key == Qt::Key_PageUp     ? "PgUp"
                         : key == Qt::Key_PageDown   ? "PgDn"
                         : key == Qt::Key_Slash      ? "Slash"
                         : "?";
        const QObject *fo = QGuiApplication::focusObject();
        std::fprintf(stderr, "[PAD->QT] %-6s press target=%s\n", kn,
                     fo ? fo->metaObject()->className() : "NULL!");
    }
    // The key press carries the BUTTON's default key (arrow/Return/...);
    // pump() rebinds action keys through AppSettings before calling this.
    //
    // PAD DISPATCH (final round of the 2026-12-22 "pad does not work"):
    // call Main.qml's padInput(key) DIRECTLY via the meta-object. Three
    // transports tried and traced today: focusObject() (no bubbling —
    // arrows died on grid tiles), focusWindow() (null when another
    // window is active), topLevelWindows().first() (bubbles, but the
    // focused item can still swallow keys: search field eats arrows, a
    // clicked tile delegate never forwards to the GridView). The QML
    // root's padInput() is ONE router for every pad key, immune to the
    // focus lottery. Keyboard input keeps the real event path.
    // NB: the method lives on the QML ROOT OBJECT (ApplicationWindow),
    // NOT window->contentItem() — that is Qt's internal QQuickRootItem
    // and carries no QML methods (probe-verified: "No such method
    // QQuickRootItem::padInput(int)"). main.cpp registers the root via
    // setQmlRoot() after engine.load().
    if (m_qmlRoot &&
            m_qmlRoot->metaObject()->indexOfMethod("padInput(int)") >= 0) {
        QMetaObject::invokeMethod(m_qmlRoot, "padInput",
                                  Q_ARG(int, int(key)));
        return;
    }
    // QML shell not mounted yet: fall back to the window event path so
    // early pad input is not simply lost.
    QQuickWindow *win = nullptr;
    const QList<QWindow *> wins = QGuiApplication::topLevelWindows();
    for (QWindow *w : wins) {
        if (auto *qw = qobject_cast<QQuickWindow *>(w)) {
            win = qw;
            break;
        }
    }
    QKeyEvent press(pressed ? QEvent::KeyPress : QEvent::KeyRelease, key,
                    Qt::NoModifier);
    if (win)
        QGuiApplication::sendEvent(win, &press);
    else if (QGuiApplication::focusObject())
        QGuiApplication::sendEvent(QGuiApplication::focusObject(), &press);
}

void Gamepad::pump()
{
    if (!m_sdlReady)
        return;
    SDL_Event ev;
    while (SDL_PollEvent(&ev)) {
        switch (ev.type) {
        case SDL_CONTROLLERDEVICEADDED:
            // Hot-plug + last-wins: a pad paired/plugged in after launch
            // must be picked up here (the user's Xbox pad arrived ~90min
            // after boot once — SDL ready joysticks=0 at startup).
            std::fprintf(stderr, "[PAD] DEVICEADDED idx=%d\n",
                         ev.cdevice.which);
            openController(ev.cdevice.which);
            break;
        case SDL_CONTROLLERDEVICEREMOVED:
            std::fprintf(stderr, "[PAD] DEVICEREMOVED idx=%d\n",
                         ev.cdevice.which);
            closeController();
            break;
        case SDL_CONTROLLERBUTTONDOWN:
        case SDL_CONTROLLERBUTTONUP: {
            const bool down = ev.type == SDL_CONTROLLERBUTTONDOWN;
            using CK = SDL_GameControllerButton;
            // Diagnostic (button-down only, no axis spam): proves SDL
            // events arrive and shows the mapped Qt key. Remove once
            // gamepad delivery is confirmed on the Deck.
            if (down)
                std::fprintf(stderr, "[PAD] button %d down\n",
                             ev.cbutton.button);
            // Action buttons re-map through the user's keyboard bindings
            // (settings overlay) so "next feed" stays on the same button
            // even after N is rebound to, say, Tab. D-pad/arrows stay
            // navigation keys (not rebindable).
            auto bind = [](const char *action, Qt::Key fallback) {
                const int k = AppSettings::instance().key(
                    QLatin1String(action));
                return k == Qt::Key_unknown ? fallback : Qt::Key(k);
            };
            switch (CK(ev.cbutton.button)) {
            case SDL_CONTROLLER_BUTTON_DPAD_UP:
                emitKey(Qt::Key_Up, down);
                break;
            case SDL_CONTROLLER_BUTTON_DPAD_DOWN:
                emitKey(Qt::Key_Down, down);
                break;
            case SDL_CONTROLLER_BUTTON_DPAD_LEFT:
                emitKey(Qt::Key_Left, down);
                break;
            case SDL_CONTROLLER_BUTTON_DPAD_RIGHT:
                emitKey(Qt::Key_Right, down);
                break;
            case SDL_CONTROLLER_BUTTON_A:
                emitKey(bind("play", Qt::Key_Return), down);
                break;
            case SDL_CONTROLLER_BUTTON_B:
                emitKey(bind("back", Qt::Key_Escape), down);
                break;
            case SDL_CONTROLLER_BUTTON_X:
                emitKey(bind("favorite", Qt::Key_F), down);
                break;
            case SDL_CONTROLLER_BUTTON_Y:
                emitKey(bind("search", Qt::Key_Slash), down);
                break;
            case SDL_CONTROLLER_BUTTON_START:
                emitKey(bind("pause", Qt::Key_Space), down);
                break;
            case SDL_CONTROLLER_BUTTON_BACK:
                emitKey(bind("mute", Qt::Key_M), down);
                break;
            case SDL_CONTROLLER_BUTTON_LEFTSHOULDER:
                emitKey(bind("prevChannel", Qt::Key_PageUp), down);
                break;
            case SDL_CONTROLLER_BUTTON_RIGHTSHOULDER:
                emitKey(bind("nextChannel", Qt::Key_PageDown), down);
                break;
            case SDL_CONTROLLER_BUTTON_LEFTSTICK:
                emitKey(bind("reload", Qt::Key_R), down);
                break;
            default:
                break;
            }
            break;
        }
        case SDL_CONTROLLERAXISMOTION: {
            if (ev.caxis.axis != SDL_CONTROLLER_AXIS_LEFTX &&
                ev.caxis.axis != SDL_CONTROLLER_AXIS_LEFTY)
                break;
            const qint16 v = ev.caxis.value;
            const qint16 ON = 12000, OFF = 8000; // hysteresis
            if (ev.caxis.axis == SDL_CONTROLLER_AXIS_LEFTX) {
                if (v < -ON && !m_leftX) {
                    m_leftX = true;
                    emitKey(Qt::Key_Left, true);
                } else if (v > -OFF && m_leftX) {
                    m_leftX = false;
                    emitKey(Qt::Key_Left, false);
                }
                if (v > ON && !m_rightX) {
                    m_rightX = true;
                    emitKey(Qt::Key_Right, true);
                } else if (v < OFF && m_rightX) {
                    m_rightX = false;
                    emitKey(Qt::Key_Right, false);
                }
            } else {
                if (v < -ON && !m_upY) {
                    m_upY = true;
                    emitKey(Qt::Key_Up, true);
                } else if (v > -OFF && m_upY) {
                    m_upY = false;
                    emitKey(Qt::Key_Up, false);
                }
                if (v > ON && !m_downY) {
                    m_downY = true;
                    emitKey(Qt::Key_Down, true);
                } else if (v < OFF && m_downY) {
                    m_downY = false;
                    emitKey(Qt::Key_Down, false);
                }
            }
            break;
        }
        default:
            break;
        }
    }
}
#endif // WORLDTV_NO_SDL

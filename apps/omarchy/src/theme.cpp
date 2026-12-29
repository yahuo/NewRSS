#include "theme.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QHash>
#include <QJsonDocument>
#include <QJsonObject>
#include <QProcess>
#include <QRegularExpression>

Theme::Theme(QObject *parent) : QObject(parent), m_directory(QDir::homePath() + "/.local/state/omarchy/current") {
    m_debounce.setSingleShot(true);
    m_debounce.setInterval(80);
    connect(&m_watcher, &QFileSystemWatcher::directoryChanged, &m_debounce, qOverload<>(&QTimer::start));
    connect(&m_watcher, &QFileSystemWatcher::fileChanged, &m_debounce, qOverload<>(&QTimer::start));
    connect(&m_debounce, &QTimer::timeout, this, &Theme::reload);
    reload();

    // Themes and the user's own config can both set the rounding, so Hyprland
    // is asked for the value in effect. It announces a reload on its event
    // socket once the new values are, and is asked again then.
    if (qEnvironmentVariableIsEmpty("HYPRLAND_INSTANCE_SIGNATURE"))
        return;
    connect(&m_events, &QLocalSocket::readyRead, this, [this] {
        while (m_events.canReadLine())
            if (m_events.readLine().startsWith("configreloaded>>"))
                askRounding();
    });
    m_events.connectToServer(qEnvironmentVariable("XDG_RUNTIME_DIR") + "/hypr/"
                                 + qEnvironmentVariable("HYPRLAND_INSTANCE_SIGNATURE") + "/.socket2.sock",
                             QIODevice::ReadOnly);
    askRounding();
}

void Theme::askRounding() {
    auto *hyprctl = new QProcess(this);
    connect(hyprctl, &QProcess::errorOccurred, hyprctl, &QObject::deleteLater);
    connect(hyprctl, &QProcess::finished, this, [this, hyprctl] {
        const auto value = QJsonDocument::fromJson(hyprctl->readAllStandardOutput()).object().value("int");
        if (value.isDouble() && value.toInt() != m_radius) {
            m_radius = value.toInt();
            emit changed();
        }
        hyprctl->deleteLater();
    });
    hyprctl->start("hyprctl", {"-j", "getoption", "decoration:rounding"});
}

void Theme::reload() {
    // A theme switch replaces links and files, so the folders above are
    // watched too, and everything is watched anew after each change.
    const QStringList watched = m_watcher.files() + m_watcher.directories();
    if (!watched.isEmpty())
        m_watcher.removePaths(watched);
    for (const QString &path : {m_directory, m_directory + "/theme", m_directory + "/theme/colors.toml"})
        if (QFileInfo::exists(path))
            m_watcher.addPath(path);

    // Every `key = "#rrggbb"` of the theme's colors.toml.
    QHash<QString, QColor> colors;
    QFile file(m_directory + "/theme/colors.toml");
    if (file.open(QIODevice::ReadOnly)) {
        static const QRegularExpression entry(R"re(^\s*([a-z0-9_]+)\s*=\s*["']?(#[0-9a-fA-F]{6})\b)re");
        while (!file.atEnd()) {
            const auto match = entry.match(QString::fromUtf8(file.readLine()));
            if (match.hasMatch())
                colors.insert(match.captured(1), QColor(match.captured(2)));
        }
    }
    // Older themes have only the terminal's numbered colors.
    auto pick = [&colors](const QString &name, const QString &numbered, const char *fallback) {
        return colors.value(name, colors.value(numbered, QColor(fallback)));
    };
    m_background = pick("background", "color0", "#0e0e10");
    m_foreground = pick("foreground", "color7", "#e6e6e9");
    m_accent = pick("accent", "color4", "#7aa2f7");
    m_urgent = pick("red", "color1", "#a55555");
    emit changed();
}

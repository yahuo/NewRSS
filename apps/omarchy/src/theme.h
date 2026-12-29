#pragma once

#include <QColor>
#include <QFileSystemWatcher>
#include <QLocalSocket>
#include <QObject>
#include <QTimer>

// Follows the Omarchy theme live: its colors, and Hyprland's window rounding
// as the radius of rows, buttons and cards.
class Theme : public QObject {
    Q_OBJECT
    Q_PROPERTY(QColor background MEMBER m_background NOTIFY changed)
    Q_PROPERTY(QColor foreground MEMBER m_foreground NOTIFY changed)
    Q_PROPERTY(QColor accent MEMBER m_accent NOTIFY changed)
    Q_PROPERTY(QColor urgent MEMBER m_urgent NOTIFY changed)
    Q_PROPERTY(int radius MEMBER m_radius NOTIFY changed)

public:
    explicit Theme(QObject *parent = nullptr);

signals:
    void changed();

private:
    void reload();
    void askRounding();

    QString m_directory;
    QColor m_background, m_foreground, m_accent, m_urgent;
    int m_radius = 0;
    QFileSystemWatcher m_watcher;
    QTimer m_debounce;
    QLocalSocket m_events;
};

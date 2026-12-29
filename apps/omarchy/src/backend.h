#pragma once

#include <QObject>
#include <QProcess>

// The Python process that keeps the data and does the fetching. It takes one
// JSON request a line and answers the same way.
class Backend : public QObject {
    Q_OBJECT

public:
    explicit Backend(const QString &script, QObject *parent = nullptr);
    ~Backend() override;

    Q_INVOKABLE void send(const QString &line);
    Q_INVOKABLE void copy(const QString &text);

signals:
    void received(const QString &line);

private:
    QProcess m_process;
};

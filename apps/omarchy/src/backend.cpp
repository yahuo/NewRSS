#include "backend.h"

#include <QClipboard>
#include <QGuiApplication>

Backend::Backend(const QString &script, QObject *parent) : QObject(parent) {
    m_process.setProcessChannelMode(QProcess::ForwardedErrorChannel);
    connect(&m_process, &QProcess::readyReadStandardOutput, this, [this] {
        while (m_process.canReadLine())
            emit received(QString::fromUtf8(m_process.readLine()));
    });
    // -B: no bytecode beside the sources, which the user cannot write anyway.
    m_process.start("python3", {"-B", script});
}

Backend::~Backend() {
    // The backend leaves when its input ends.
    m_process.disconnect(this);
    m_process.closeWriteChannel();
    if (!m_process.waitForFinished(2000)) {
        m_process.kill();
        m_process.waitForFinished(1000);
    }
}

void Backend::send(const QString &line) {
    m_process.write(line.toUtf8() + '\n');
}

void Backend::copy(const QString &text) {
    QGuiApplication::clipboard()->setText(text);
}

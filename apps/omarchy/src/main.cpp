#include <QDir>
#include <QFontDatabase>
#include <QGuiApplication>
#include <QLocalServer>
#include <QLocalSocket>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickWindow>
#include <QStandardPaths>

#include "backend.h"
#include "theme.h"

int main(int argc, char *argv[]) {
    QGuiApplication app(argc, argv);
    app.setApplicationName("newrss-reader");
    app.setOrganizationName("newrss-reader");
    // The window's app id, by which the dock finds the desktop entry and its icon.
    app.setDesktopFileName("newrss-reader");

    // Two readers would write the same database, so a second start raises the
    // window of the first and leaves.
    const QString socket =
        QStandardPaths::writableLocation(QStandardPaths::RuntimeLocation) + "/newrss-reader.socket";
    QLocalSocket first;
    first.connectToServer(socket);
    if (first.waitForConnected(500))
        return 0;
    QLocalServer::removeServer(socket);
    QLocalServer instance;
    instance.listen(socket);

    const QString data = QDir(QCoreApplication::applicationDirPath()).absoluteFilePath("../share/newrss-reader");
    // Chinese is set in LXGW WenKai, which is installed for this app only.
    QFontDatabase::addApplicationFont(data + "/fonts/LXGWWenKai-Regular.ttf");
    QFontDatabase::addApplicationFont(data + "/fonts/LXGWWenKai-Medium.ttf");

    Theme theme;
    Backend backend(data + "/backend/main.py");
    QQmlApplicationEngine engine;
    engine.rootContext()->setContextProperty("theme", &theme);
    engine.rootContext()->setContextProperty("backend", &backend);
    engine.load(QUrl("qrc:/Main.qml"));
    if (engine.rootObjects().isEmpty())
        return 1;

    QObject::connect(&instance, &QLocalServer::newConnection, &app, [&instance, &engine] {
        while (QLocalSocket *other = instance.nextPendingConnection())
            other->deleteLater();
        auto *window = qobject_cast<QQuickWindow *>(engine.rootObjects().constFirst());
        window->show();
        window->raise();
        window->requestActivate();
    });

    return app.exec();
}

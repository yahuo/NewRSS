#include <QDir>
#include <QFile>
#include <QFontDatabase>
#include <QGuiApplication>
#include <QLocalServer>
#include <QLocalSocket>
#include <QProcess>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QStandardPaths>
#include <QtWebEngineQuick/qtwebenginequickglobal.h>

#include "backend.h"
#include "theme.h"

// Omarchy redraws an app's icon in the theme's colors from a template among the
// user's own icons, where a package may not write, so the app puts its
// templates there when they are missing and has the icons drawn again. Only
// inside an Omarchy session: without OMARCHY_PATH the redraw finds none of the
// built-in icons and takes them all away.
static void installIconTemplates(const QString &data) {
    if (qEnvironmentVariableIsEmpty("OMARCHY_PATH"))
        return;
    const QString name = "newrss-reader.svg.tpl";
    const QDir packaged(data + "/icons");
    bool added = false;
    for (const QString &set : packaged.entryList(QDir::Dirs | QDir::NoDotAndDotDot)) {
        const QDir mine(QDir::homePath() + "/.config/omarchy/icons/" + set);
        if (mine.exists(name))
            continue;
        mine.mkpath(".");
        added |= QFile::copy(packaged.filePath(set + "/" + name), mine.filePath(name));
    }
    if (added)
        QProcess::startDetached("omarchy-theme-set-icons");
}

int main(int argc, char *argv[]) {
    // Videos play in a web view, which has to be set up before the app is.
    QtWebEngineQuick::initialize();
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
    installIconTemplates(data);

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
        QMetaObject::invokeMethod(engine.rootObjects().constFirst(), "bringForward");
    });

    return app.exec();
}

cmake_minimum_required(VERSION 3.21)
project(newrss-reader LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)

find_package(Qt6 REQUIRED COMPONENTS Gui Network Qml Quick WebEngineQuick)
include(GNUInstallDirs)

add_executable(newrss-reader src/main.cpp src/backend.cpp src/theme.cpp src/resources.qrc)
target_link_libraries(newrss-reader PRIVATE Qt6::Gui Qt6::Network Qt6::Qml Qt6::Quick Qt6::WebEngineQuick)

# The app looks for its backend and fonts in ../share/newrss-reader, seen from
# its own folder, so it runs from whatever prefix it is installed under.
install(TARGETS newrss-reader RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
install(DIRECTORY backend DESTINATION ${CMAKE_INSTALL_DATADIR}/newrss-reader FILES_MATCHING PATTERN "*.py")
install(FILES share/newrss-reader.desktop DESTINATION ${CMAKE_INSTALL_DATADIR}/applications)
# The packaged icon. Omarchy's icon sets redraw it in the theme's colors from
# the templates in share/icons, once those are in ~/.config/omarchy/icons.
install(FILES share/newrss-reader.svg DESTINATION ${CMAKE_INSTALL_DATADIR}/icons/hicolor/scalable/apps)
install(DIRECTORY share/icons DESTINATION ${CMAKE_INSTALL_DATADIR}/newrss-reader)

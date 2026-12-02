// VSDJ Pro macOS CI compat implementation of MachineCode.
// Runner-only overlay: this file replaces the Windows WMI implementation in
// the ephemeral source tree on macOS runners. Never copied into the Windows
// source tree, never committed to the product repository.
// Semantics kept identical to the Windows build:
//   SHA256(uuid | cpu | vol | "VSDJ-Pro-2026-Salt"), upper-case, left(32).

#include "machinecode.h"

#include <QCryptographicHash>
#include <QDebug>
#include <QSysInfo>
#include <QStringList>

#include <sys/sysctl.h>

namespace vsdj {
namespace {

const char kSalt[] = "VSDJ-Pro-2026-Salt";

QString sysctlString(const char* name) {
    char buf[256] = {0};
    size_t len = sizeof(buf);
    if (sysctlbyname(name, buf, &len, nullptr, 0) != 0) {
        return QString();
    }
    return QString::fromUtf8(buf).trimmed();
}

QString platformUuid() {
    // Qt 6 exposes IOPlatformUUID on macOS; fall back to sysctl for older SDKs.
    const QString fromQt = QString::fromUtf8(QSysInfo::machineUniqueId()).trimmed();
    if (!fromQt.isEmpty()) {
        return fromQt;
    }
    const QString fromSysctl = sysctlString("kern.uuid");
    if (!fromSysctl.isEmpty()) {
        return fromSysctl;
    }
    return sysctlString("hw.model");
}

QString sha256Hex(const QByteArray& data) {
    return QString::fromLatin1(
                   QCryptographicHash::hash(data, QCryptographicHash::Sha256).toHex())
            .toUpper();
}

} // namespace

QString MachineCode::generate() {
    const QString uuid = platformUuid();
    const QString cpu = sysctlString("machdep.cpu.brand_string");
    const QString vol = sysctlString("kern.uuid");

    if (uuid.isEmpty() && cpu.isEmpty() && vol.isEmpty()) {
        qWarning() << "[VSDJ] 机器码生成失败：所有硬件分量均为空";
        return QString();
    }
    return sha256Hex((uuid + '|' + cpu + '|' + vol + '|' + QString::fromLatin1(kSalt))
                             .toUtf8())
            .left(32);
}

QString MachineCode::components() {
    return QStringLiteral(
                   "{\"uuid\":\"%1\",\"cpu\":\"%2\",\"vol\":\"%3\"}")
            .arg(platformUuid(),
                    sysctlString("machdep.cpu.brand_string"),
                    sysctlString("kern.uuid"));
}

} // namespace vsdj

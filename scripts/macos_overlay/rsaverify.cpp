// VSDJ Pro macOS CI compat implementation of RsaVerify.
// Runner-only overlay: replaces the Windows CNG/BCrypt implementation in the
// ephemeral macOS source tree. Keeps the same wire contract:
//   base64url(signature) over RSA-2048 / PKCS#1 v1.5 / SHA-256 digest.
// Uses Apple Security.framework (SecKeyVerifySignature) instead of BCrypt.

#include "rsaverify.h"

#include <QCryptographicHash>
#include <QDebug>
#include <QString>

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>

#include "vsdj/vsdjpublickey.h"

namespace vsdj {
namespace {

int b64Val(char c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '-') return 62;
    if (c == '_') return 63;
    return -1;
}

QByteArray b64urlDecode(const QString& s) {
    QByteArray out;
    out.reserve(s.size() * 3 / 4 + 3);
    int val = 0, valb = -8;
    for (QChar ch : s) {
        const int v = b64Val(ch.toLatin1());
        if (v < 0) {
            continue;
        }
        val = (val << 6) + v;
        valb += 6;
        if (valb >= 0) {
            out.append(char((val >> valb) & 0xFF));
            valb -= 8;
        }
    }
    return out;
}

QByteArray publicKeyDer() {
    QString body = QString::fromUtf8(kVsdjPublicKeyPem);
    body.remove("-----BEGIN PUBLIC KEY-----");
    body.remove("-----END PUBLIC KEY-----");
    body.remove('\r');
    body.remove('\n');
    return QByteArray::fromBase64(body.toLatin1());
}

} // namespace

bool RsaVerify::verify(const QByteArray& payload, const QString& signatureB64) {
    const QByteArray sig = b64urlDecode(signatureB64);
    const QByteArray der = publicKeyDer();
    if (sig.isEmpty() || payload.isEmpty() || der.isEmpty()) {
        return false;
    }

    CFDataRef keyData = CFDataCreate(kCFAllocatorDefault,
            reinterpret_cast<const UInt8*>(der.constData()),
            static_cast<CFIndex>(der.size()));
    if (!keyData) {
        return false;
    }

    const void* keys[] = {kSecAttrKeyType, kSecAttrKeyClass};
    const void* vals[] = {kSecAttrKeyTypeRSA, kSecAttrKeyClassPublic};
    CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault,
            keys,
            vals,
            2,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
    if (!attrs) {
        CFRelease(keyData);
        return false;
    }

    SecKeyRef key = SecKeyCreateWithData(keyData, attrs, nullptr);
    CFRelease(attrs);
    CFRelease(keyData);
    if (!key) {
        qWarning() << "[VSDJ] macOS 公钥导入失败";
        return false;
    }

    const QByteArray digest =
            QCryptographicHash::hash(payload, QCryptographicHash::Sha256);
    CFDataRef digestData = CFDataCreate(kCFAllocatorDefault,
            reinterpret_cast<const UInt8*>(digest.constData()),
            static_cast<CFIndex>(digest.size()));
    CFDataRef sigData = CFDataCreate(kCFAllocatorDefault,
            reinterpret_cast<const UInt8*>(sig.constData()),
            static_cast<CFIndex>(sig.size()));

    bool ok = false;
    if (digestData && sigData) {
        ok = SecKeyVerifySignature(key,
                kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA256,
                digestData,
                sigData,
                nullptr);
    }
    if (digestData) {
        CFRelease(digestData);
    }
    if (sigData) {
        CFRelease(sigData);
    }
    CFRelease(key);
    return ok;
}

} // namespace vsdj

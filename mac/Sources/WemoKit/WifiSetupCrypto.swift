import CommonCrypto
import CryptoKit
import Foundation

/// How a Wemo expects the home Wi-Fi password to be scrambled during setup.
///
/// Ported line by line from pywemo 2.1.2 `Device.encrypt_aes128` and
/// `api/wifi_setup.encrypt_password` (which credit Vadim Kantorov's
/// "wemosetup"). Checked against 60 test vectors produced by pywemo itself
/// (Tests/WemoKitTests/Fixtures/encryption-vectors.json).
///
/// This is Belkin's scheme, not real security: MD5 key derivation and a fixed
/// IV built from the device's MAC and serial. It only protects the password
/// on the device's own open setup network for a few seconds.
/// The password is never stored or logged; it only lives in memory for the call.
public enum WifiSetupCrypto {
    public enum Failure: LocalizedError, Equatable {
        case emptyPassword, badMetaInfo, badMethod, tooLong, cryptoFailed
        public var errorDescription: String? {
            switch self {
            case .emptyPassword: return "A Wi-Fi password is required."
            case .badMetaInfo: return "The device did not report the information needed for setup."
            case .badMethod: return "Unknown encryption method."
            case .tooLong: return "Wemo devices accept Wi-Fi passwords of up to about 180 characters."
            case .cryptoFailed: return "Password encryption failed."
            }
        }
    }

    /// `metainfo.GetMetaInfo` -> "MAC|serial|sku|firmware|setupSSID|model|..."
    public struct MetaInfo: Sendable {
        public var mac: String
        public var serial: String
        public init(_ raw: String) throws {
            let parts = raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 6, raw.allSatisfy({ !$0.isNewline && $0 != "\0" }) else { throw Failure.badMetaInfo }
            mac = parts[0]; serial = parts[1]
        }
    }

    /// pywemo's auto-detection (Device._setup): rtos=1 and iot!=1 -> method 2,
    /// otherwise method 1. Lengths are appended for methods 1 and 3.
    public static func detectMethod(extras: [String: String]) -> (method: Int, addLengths: Bool) {
        let rtos = extras["rtos"] == "1", iot = extras["iot"] == "1"
        let method = (rtos && !iot) ? 2 : 1
        return (method, method != 2)
    }

    public static func encrypt(password: String, metaInfo: String, method: Int, addLengths: Bool) throws -> String {
        guard !password.isEmpty else { throw Failure.emptyPassword }
        let meta = try MetaInfo(metaInfo)
        let mac = Array(meta.mac), serial = meta.serial
        func sub(_ a: Int, _ b: Int) -> String { String(mac[min(a, mac.count)..<min(b, mac.count)]) }

        let keydata: String
        switch method {
        case 1:
            keydata = sub(0, 6) + serial + sub(6, 12)
        case 2:
            keydata = sub(0, 6) + serial + sub(6, 12) + "b3{8t;80dIN{ra83eC1s?M70?683@2Yf"
        case 3:
            // pywemo derives this from "Onboard$Application@Device&Information#Wemo";
            // the result is this constant (see the comment in pywemo).
            let extra = "b2Ujb3Rtb24mY3ZEbmlhaXBBZGFiT25v"
            keydata = sub(0, 3) + sub(9, 12) + serial + extra + sub(6, 9) + sub(3, 6)
        default:
            throw Failure.badMethod
        }
        let salt = String(keydata.prefix(8)), iv = String(keydata.prefix(16))
        guard Array(iv.utf8).count == 16 else { throw Failure.badMetaInfo }

        // key = MD5(keydata + salt)[:16]; AES-128-CBC; PKCS7 padding; base64.
        let key = Array(Insecure.MD5.hash(data: Data((keydata + salt).utf8)))
        let plain = Array(password.utf8)
        var out = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
        var outLen = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                             key, kCCKeySizeAES128, Array(iv.utf8), plain, plain.count, &out, out.count, &outLen)
        guard status == kCCSuccess else { throw Failure.cryptoFailed }
        var encrypted = Data(out[0..<outLen]).base64EncodedString()

        if addLengths {
            // Wemo expects "xxyy": encrypted length then original length, 2 hex digits each.
            // pywemo uses len(password), i.e. the number of characters (code points).
            let lenEncrypted = encrypted.count, lenOriginal = password.unicodeScalars.count
            guard lenEncrypted <= 255, lenOriginal <= 255 else { throw Failure.tooLong }
            encrypted += String(format: "%02x%02x", lenEncrypted, lenOriginal)
        }
        return encrypted
    }
}

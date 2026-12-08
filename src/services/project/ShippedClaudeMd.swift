import CryptoKit
import Foundation

/// `CLAUDE.md` files older Blitz versions created in projects from
/// `src/resources/CLAUDE.md.template` (removed). Blitz no longer creates `CLAUDE.md`:
/// it hid a project's `AGENTS.md` from Claude Code, and it was never refreshed.
/// A project's `CLAUDE.md` is deleted only when it is byte-identical to one of these.
enum ShippedClaudeMd {
    /// SHA-256 of every template version in git history (2bdd93c to 84deaea) with each
    /// header Blitz substituted (Swift / React Native / Flutter) and the React Native
    /// sections on and off, plus the fallback text used when the template was missing.
    static let hashes: Set<String> = [
        "bd3362c1ee070c3e3198ec1291672a08950440a94292399d7d3811603d46e6a5", // 1b6e734 Flutter rn=False
        "7b624268b33c7f120fab40865ca85af77b3f95a2d5f46e9d38d4017229dc47a0", // 1b6e734 Flutter rn=True
        "d8d8b7005ee0339ae98501a1bfa3e8f10ea044a4dc49a42e38d21d326698ae56", // 1b6e734 React rn=False
        "7444c4bb0ee486c8cbb5b07d67f929179fbd7f016c77adc079d144788b52a225", // 1b6e734 React rn=True
        "ff269f4a24bdcbbe2c45e9d28cdb40673a838607f5a1252efeb802e2ae038b97", // 1b6e734 Swift rn=False
        "516317082651062dfe7be5cf0531fa3659cd00e9f25fe8df3197778f2fe11f48", // 1b6e734 Swift rn=True
        "634adc91f030a95268e7f724c95388decc26e7b8d5f410f2f22e048d809584f4", // 2bdd93c Flutter rn=False
        "a91e28f4399f63e85be62cdf96bf583d4397860b217ba218b26a1375031c4966", // 2bdd93c Flutter rn=True
        "40081c70fa5de7f58f9763e1b3ef09d55a424650f5a8d729ef27e9d124f5ea64", // 2bdd93c React rn=False
        "e89fd621651ed3bd68c23bfe05b9eacf587a2281ed5a254a82e8c38e95e9c130", // 2bdd93c React rn=True
        "09c40a8bf7f825096c77bc2bf6ee6c38a0012d7e9b4f53bd73f0ddc8d10e6ff3", // 2bdd93c Swift rn=False
        "445e949c7ff96334be66a6d528dd6a182f8ff369201699b5df4d0eb64041a07b", // 2bdd93c Swift rn=True
        "dcbbb4556377152212d61f34da7b1b385d26618d2532253a35bd0fc90e2f5e5f", // 4035e1b Flutter rn=False
        "ec0848bffd278995dc8a13570a0c18dd93a66757ce948c90f83f84867dd90e73", // 4035e1b React rn=False
        "dd587255d2b1e873e0d30e1879eb5598e0c3c2717c75efef92bdaf9e3200e650", // 4035e1b Swift rn=False
        "5ef48be60f7b05bf70ca7158435d535cea2d359f3b3fb06f43abfbb272fcc069", // 50495cb Flutter rn=False
        "933cba3efc856aed0279dace39414595bfe5c086aae5545d3a061bdf7a3ce020", // 50495cb Flutter rn=True
        "92dccd8aef73b7fc278fbd8e92650fcfcb5cca2326c8d5e6d8bf6a6cfae09352", // 50495cb React rn=False
        "7734d43837a21544b417f7c292ed251ace7309b0cffb68aacb15d8c28c3fbefd", // 50495cb React rn=True
        "54c4acca29b2ca4097f8125d19cd0218975c53d4948afcc6e0e7b3aedb533c46", // 50495cb Swift rn=False
        "1666379f180a8e5693b27df386a3af1ed34a61e8b58839938d8849271905b1a4", // 50495cb Swift rn=True
        "45a1b742eca9ffe488fac67f0579a323319778bb7de141dc3b940e92ec8d2b99", // 603d2e2 Flutter rn=False
        "0a8118eb03ae8de037d6a6611295ed00536cba577f4a218d1e685f3fb022b369", // 603d2e2 React rn=False
        "1fc0a2a642e6348b783cfd10944ee0276db4223d9907edd8d02989b16c0b9d1a", // 603d2e2 Swift rn=False
        "7f9847a294da929a5ad97a25d2e7eb40820c326d8775dc75782903f76450d66b", // 644f8ff Flutter rn=False
        "b239274d928dae00b51c3cbdf0c1a10164b918ee7b72830f91602616e954552f", // 644f8ff React rn=False
        "010ad97a2a19eb1734784a8de8a35259064090b19f07d3fb9006951cdf8a7575", // 644f8ff Swift rn=False
        "ddf1dcda46b80576999385736c6a09f98d3a941c88543e181c06e67dee0efdc3", // 6f561e2 Flutter rn=False
        "9503803ddecb7ffa3ccd8722db1c0df26adfb9ec3089c18362428eed65972369", // 6f561e2 React rn=False
        "499e6c75abd19e3c6e9e1457c1cdbf27e0897ec0a5b22d0091416552890402af", // 6f561e2 Swift rn=False
        "047a633560ed7dcaffbcda7674fdb91a61434743ebd5d15d808aaa320762ebe7", // 7c92584 Flutter rn=False
        "d50bbd2f251e00760217770dd8ae06ade20d8156b0cc3d9e33d8016fd07c72c1", // 7c92584 React rn=False
        "2ce8efa5836a7a65bd9af8a8d67972e3aa0daf9b99b5e5ea4fd81fdb36132581", // 7c92584 Swift rn=False
        "e78e80749b75d6b3dbfbcf70a8525560e1deb7d69722e33581fcd2a6850114e8", // 84deaea Flutter rn=False
        "4f065ef3cbc96de60b0bd3cfeec9c4881dea034b3382143bdc79ab8992ed3206", // 84deaea React rn=False
        "9e943858c56e08fdcee2c50609a8d8e22c24eb79cd3a17da3187c9223a079fb8", // 84deaea Swift rn=False
        "f43160fb042ea4e9bdf62aae5388bdb637f89d040d859eb4105110062d09a8b6", // 8efe1eb Flutter rn=False
        "f057cdc87fe2da8ca245fe6880979e7797960d14d27c2c8efd1d7904807dac01", // 8efe1eb React rn=False
        "820bd8fcc4cd2ba8710b421b892dcd5b5dc70a8e4cea0ac1c22ba40b5f593d0f", // 8efe1eb Swift rn=False
        "59f59f408334396f157e03d39e499067c4e44a0565b666b73e2e52a9a19db595", // 910fec8 Flutter rn=False
        "4f10c88fe79e004df7121cb63a0213c962628c0f89c1fdf81ebcba73c49807d7", // 910fec8 React rn=False
        "0de2721c8041a9d79c29575fefaf4f7671fa7f7eee104c18cd72b4db7a16bb2d", // 910fec8 Swift rn=False
        "de9a05c2afbfb58cf0ff2d578d8d387771b3de1994e622d9ce9e8bef24fee3c3", // b779f34 Flutter rn=False
        "1fa2c72b904c18ed228b166e263a13e255cd50283bff0bfae2e4bd42f27c7036", // b779f34 Flutter rn=True
        "f59d02be51e58b00b41d7de80fd6a444f25301e9a3fa7972740578075f58c218", // b779f34 React rn=False
        "3876ae943edaaf33a51d9eb7cc850da79741a68ec6f8164f10c2a7e1aac06cd9", // b779f34 React rn=True
        "763f9ec42b4da04885d3386e9e21d633540d0d2a801a671cebf4daf609cc852d", // b779f34 Swift rn=False
        "491a533f671a9c79b04c7e039dbbe2ad36c7e688effcfcc9ee55bc85c5cf84ca", // b779f34 Swift rn=True
        "5be7e39627c5bfe0336928362ece99adcdc2954b2bb409e91af94a199a6f89d1", // e04a911 Flutter rn=False
        "98e26b2667bfd5eb0c2dc72812f9927c9b9616fa502b60e2426d0fa53bfb49bd", // e04a911 React rn=False
        "5240ec85f8bfd27a5040a6a589ef730a16e92e9a543fd3675d36496a3b21a84c", // e04a911 Swift rn=False
        "1495c7fce4476d647167ce16100aaf4af3cdfebcf2b5fecd6361f5262edd2def", // e1b3fdd Flutter rn=False
        "bcd3430fb72d626640a29fa92237b0aa812e2fbd4cbfeec4b57a326395932fd7", // e1b3fdd React rn=False
        "bcbf676b5399b3cf94d52006caa262351e1e903514b703aca863bcff1f035c76", // e1b3fdd Swift rn=False
        "8618126a0da9446c814272e05d67c5e848481e3efd596a3ac2e085f26f260ca5", // edf2ead Flutter rn=False
        "f5132472da332e01555c3129f1c0f9626cc446e7f0e3dce6f2e35423e5a81ac2", // edf2ead React rn=False
        "535217a121eb7556c33e9cb56387a808561809c67539097aec1ac58a7ddbfc4b", // edf2ead Swift rn=False
        "d76eb2e710a5c9c03f78c9a33be0cd5f4d9ce2cb9992343cf01dea5d9022df33", // fallback
    ]

    static func isShipped(_ data: Data) -> Bool {
        hashes.contains(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    /// Deletes `<project>/CLAUDE.md` when it is a regular file Blitz shipped unchanged,
    /// after backing it up beside itself. Returns true when it was deleted.
    @discardableResult
    static func removeIfShipped(projectDir: URL, fileManager fm: FileManager = .default) -> Bool {
        let file = projectDir.appendingPathComponent("CLAUDE.md")
        guard ProjectPathGuard.isRegularFile(file, fm),
              ProjectPathGuard.isSafeToWrite(file, under: projectDir, fileManager: fm),
              let data = try? Data(contentsOf: file), isShipped(data) else { return false }
        do {
            try UserFileBackup.backUp(file, fileManager: fm)
            try fm.removeItem(at: file)
            return true
        } catch {
            print("[ShippedClaudeMd] Not removing \(file.path): \(error)")
            return false
        }
    }
}

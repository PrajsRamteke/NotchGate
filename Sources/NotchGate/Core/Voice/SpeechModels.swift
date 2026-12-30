import Foundation

/// A tinyasr language pack: the recognizer for a few related languages, downloaded once
/// from Hugging Face (about 32–40 MB). It runs on this Mac with the tinyasr library built
/// into NotchGate (see `TinyASR`), with no account or API key, and audio never leaves it.
///
/// Every file is pinned to a commit, so the checksums never go stale.
struct SpeechModel: Identifiable, Equatable, Sendable {
    /// One file to download, checked against its published size and SHA-256.
    struct File: Equatable, Sendable {
        /// Where it goes in the model's folder.
        let path: String
        let url: URL
        let size: Int64
        let sha256: String
    }

    /// The recognizer and the speech detector it needs, as every pack's folder holds them.
    static let recognizerFile = "model.tzf.gz"
    static let speechDetectorFile = "silero_vad.onnx.gz"

    /// The pack's name in the tinyasr repository, e.g. "en-ru-uk".
    let id: String
    /// The languages it's for, e.g. "English, Russian, Ukrainian".
    let name: String
    let languages: [VoiceLanguage]
    let files: [File]

    var downloadSize: Int64 { files.reduce(0) { $0 + $1.size } }

    static func == (lhs: SpeechModel, rhs: SpeechModel) -> Bool { lhs.id == rhs.id }

    static func withID(_ id: String) -> SpeechModel? {
        catalog.first { $0.id == id }
    }
}

// MARK: Catalog

extension SpeechModel {
    static let page = URL(string: "https://huggingface.co/TelegramMessenger/TinyASR")!

    /// Every language pack. Each language is offered once, from the pack that hears it best;
    /// the codes are the ones the model files name.
    static let catalog: [SpeechModel] = [
        pack("en-ru-uk", "English, Russian, Ukrainian", size: 33_400_935, sha256: "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53",
             [("en", "English"), ("ru", "Russian"), ("uk", "Ukrainian")]),
        pack("en-es-it-pt", "Spanish, Italian, Portuguese", size: 32_201_841, sha256: "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20",
             [("es", "Spanish"), ("it", "Italian"), ("pt", "Portuguese")]),
        pack("hi-mr-ur", "Hindi, Marathi, Urdu", size: 31_845_582, sha256: "e3e961db0dfb0fc7508b70015280a1e7aae97d5a458840ca08b7d475e59a94ed",
             [("hi", "Hindi and Hinglish"), ("hi-Deva", "Hindi (Devanagari only)"), ("mr", "Marathi"), ("mr-Deva", "Marathi (Devanagari only)"), ("ur", "Urdu")]),
        pack("fr-de", "French, German", size: 32_274_593, sha256: "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226",
             [("fr", "French"), ("de", "German")]),
        pack("gu-bn-pa-si-or-as", "Gujarati, Punjabi, Sinhala, Odia, Assamese", size: 38_290_793, sha256: "5199fb8981ed019731d7baa1b078043607814b9c10ee76f0ef741a4583d9c83d",
             [("gu", "Gujarati"), ("pa", "Punjabi"), ("si", "Sinhala"), ("or", "Odia"), ("as", "Assamese")]),
        pack("bn", "Bengali", size: 35_834_382, sha256: "acf676cdf33b97072f83224a5af7af105f1a4d86d7e448b6a4afc5d387cba791",
             [("bn", "Bengali")]),
        pack("ta-te-kn-ml", "Tamil, Telugu, Kannada, Malayalam", size: 38_749_394, sha256: "650a602c38c3472f0edc7aed79419fa059dc1b8887dc2e49e2333503add04853",
             [("ta", "Tamil"), ("te", "Telugu"), ("kn", "Kannada"), ("ml", "Malayalam")]),
        pack("zh", "Chinese", size: 37_248_428, sha256: "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59",
             [("zh-Hans", "Chinese (Simplified)"), ("zh-Hant", "Chinese (Traditional)")]),
        pack("yue", "Cantonese", size: 39_728_127, sha256: "8e7cce5aed5c546930259bb7f0eb5073b72194c2a403775b5b30e00c32fec29e",
             [("yue", "Cantonese")]),
        pack("ja", "Japanese", size: 38_764_152, sha256: "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7",
             [("ja", "Japanese"), ("ja-Hira", "Japanese (Hiragana)"), ("ja-Kana", "Japanese (Katakana)")]),
        pack("ko", "Korean", size: 37_771_646, sha256: "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0",
             [("ko", "Korean")]),
        pack("ar", "Arabic", size: 31_288_180, sha256: "ab77dcb6a17fd2b4b0d0ecf1534f6b1147ab28dbabcd6e5a4c4340bdd5eeb4e3",
             [("ar", "Arabic"), ("ar-DZ", "Arabic (Algeria)"), ("ar-EG", "Arabic (Egypt)"), ("ar-Gulf", "Arabic (Gulf)"), ("ar-IQ", "Arabic (Iraq)"), ("ar-Levantine", "Arabic (Levant)"), ("ar-LY", "Arabic (Libya)"), ("ar-MR", "Arabic (Mauritania)"), ("ar-MA", "Arabic (Morocco)"), ("ar-SD", "Arabic (Sudan)"), ("ar-TN", "Arabic (Tunisia)"), ("ar-YE", "Arabic (Yemen)")]),
        pack("fa", "Persian", size: 35_815_690, sha256: "88dce8f9af55e337f325834222808017fe5764a35e5a8ac52375b4779808e71f",
             [("fa", "Persian")]),
        pack("he", "Hebrew", size: 37_799_563, sha256: "dcda824d137c690816796803af6dfccaab82beb3a1d9387e446803b12aa2d365",
             [("he", "Hebrew")]),
        pack("tr-az", "Turkish, Azerbaijani", size: 31_313_496, sha256: "8c24de3262e4615cb0734a32be7ebf9e48eaddf60d9a9bfd4f95d16bb0691a78",
             [("tr", "Turkish"), ("az", "Azerbaijani")]),
        pack("nl-sv-no-da-is-af", "Dutch, Afrikaans and Nordic", size: 38_278_216, sha256: "f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234",
             [("nl", "Dutch"), ("sv", "Swedish"), ("no-Bokmål", "Norwegian (Bokmål)"), ("no-Nynorsk", "Norwegian (Nynorsk)"), ("da", "Danish"), ("is", "Icelandic"), ("af", "Afrikaans")]),
        pack("pl-cs-sk", "Polish, Czech, Slovak", size: 31_813_763, sha256: "66ecf9a7b787e9dc77e8b1eb56357e38f309101ea8c531825b34961f8da891fd",
             [("pl", "Polish"), ("cs", "Czech"), ("sk", "Slovak")]),
        pack("bg-sr-hr-bs-sl-mk", "South Slavic", size: 36_792_910, sha256: "5a0818f88129b4ca15a6e5684901329a056661d9b8b8025d69ac8bb242d9d189",
             [("bg", "Bulgarian"), ("sr", "Serbian (Cyrillic)"), ("sr_latn", "Serbian (Latin)"), ("hr", "Croatian"), ("bs", "Bosnian"), ("sl", "Slovenian"), ("mk", "Macedonian")]),
        pack("be", "Belarusian", size: 36_771_925, sha256: "550c75a2e67f7d9a8f9a294a30d174ea3d4e6823035ce7905581f034c406f744",
             [("be", "Belarusian")]),
        pack("hu-fi-et", "Hungarian, Finnish, Estonian", size: 37_774_766, sha256: "1a9748a89206e1dd0d34111d36e9c26e6ce81118da9258287601adcaaebca353",
             [("hu", "Hungarian"), ("fi", "Finnish"), ("et", "Estonian")]),
        pack("lt-lv", "Lithuanian, Latvian", size: 36_807_639, sha256: "908d833e27a77289c20ff114b9567e45836d33eb7b79af037df649906b7d6991",
             [("lt", "Lithuanian"), ("lv", "Latvian")]),
        pack("ro-sq", "Romanian, Albanian", size: 36_809_390, sha256: "3ded1e7a2330cf38ebabbf1521d90f91ab6f3c32fbf01be009910fc190546d91",
             [("ro", "Romanian"), ("sq", "Albanian")]),
        pack("el", "Greek", size: 35_845_004, sha256: "d3f8672c1908d2bcc34c92ee33b32ea89deea0c0e94559b923d5b4a7f3cc2361",
             [("el", "Greek")]),
        pack("ka-hy", "Georgian, Armenian", size: 36_813_389, sha256: "28977ea8f4dae34968e1bc8f717dc8c34773fdbad97e5991c4fa369e22e5d73b",
             [("ka", "Georgian"), ("hy", "Armenian")]),
        pack("id-ms", "Indonesian, Malay", size: 31_307_736, sha256: "5f4dc3a9a59b4ffbac3dfcef3cbd487c1859cb3967f38c1400e7a85230ae7eac",
             [("id", "Indonesian"), ("ms", "Malay")]),
        pack("vi", "Vietnamese", size: 36_794_068, sha256: "57435cb0ccc03aabd571b15fe550dcb5474f7abc75d4e7f541aaa7d5cf6d25fe",
             [("vi", "Vietnamese")]),
        pack("th-lo", "Thai, Lao", size: 36_804_870, sha256: "0293cfe94a3a344c308365e348570427d6436f7bcc737da961d69eedc4c2b7d8",
             [("th", "Thai"), ("lo", "Lao")]),
        pack("en-km", "Khmer", size: 30_127_841, sha256: "3c967ecf85208ef859f8610084df306b844f01a82f072aeda1413f960774d590",
             [("km", "Khmer")]),
        pack("my", "Burmese", size: 35_838_550, sha256: "d0deec7b8c745e5f66424c3b98e745d300b0c5f881372a040216dfcbdffda7ce",
             [("my", "Burmese")]),
        pack("uz", "Uzbek", size: 34_192_838, sha256: "28593eb4d94907077162a508c3953913e25ee1ae7e1c49888812e86e4a955546",
             [("uz-Latn", "Uzbek (Latin)"), ("uz-Cyrl", "Uzbek (Cyrillic)"), ("uz-Latin-Russian", "Uzbek (mixed with Russian)")]),
        pack("kk-ky", "Kazakh, Kyrgyz", size: 37_766_858, sha256: "9af0bc3bb49824d7c5e02a9f81118b19d5d8984af75479a8ab18e8e0ccc7bd12",
             [("kk", "Kazakh"), ("ky", "Kyrgyz")]),
        pack("tt-ba", "Tatar, Bashkir", size: 37_754_681, sha256: "3417ec872ce7cd9fff0935534a01d788d05b66d5c3e1b6c84f2b46d020442052",
             [("tt", "Tatar"), ("ba", "Bashkir")]),
        pack("tg", "Tajik", size: 36_742_394, sha256: "362f72d70df36b7c7dfeb78b440165d2c3035468dcb39eed0997aa371ebe2f69",
             [("tg", "Tajik")]),
        pack("tk", "Turkmen", size: 36_778_359, sha256: "17c8a03f92f6a80f3d20536fea81b685b8fe801f7b2226c767cf0f27fb27c967",
             [("tk", "Turkmen")]),
        pack("mn", "Mongolian", size: 36_715_471, sha256: "4ad0c074a4996f2e7de27a96504b5967fb53dc218b1c701c7c7b34d87f50f295",
             [("mn", "Mongolian")]),
        pack("ku", "Kurdish", size: 36_787_158, sha256: "142e1985f19571e75761fecd7d40d27d67f6c21090e4245cdebbb28205b08ae8",
             [("ku-Kurmanji", "Kurdish (Kurmanji)"), ("ku-Sorani", "Kurdish (Sorani)")]),
        pack("am", "Amharic", size: 36_730_123, sha256: "51a75b6df8bdc1b1d220015c5a9849499dfe63b8e1c59b7e9d4fa5777f6bb827",
             [("am", "Amharic")]),
    ]

    private static let speechDetector = file(
        "silero_vad.onnx.gz", to: speechDetectorFile, size: 1_936_861,
        sha256: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13"
    )

    private static func pack(
        _ id: String, _ name: String, size: Int64, sha256: String, _ languages: [(code: String, title: String)]
    ) -> SpeechModel {
        SpeechModel(
            id: id,
            name: name,
            languages: languages.map { VoiceLanguage(id: $0.code, title: $0.title, modelID: id) },
            files: [file("\(id).tzf.gz", to: recognizerFile, size: size, sha256: sha256), speechDetector]
        )
    }

    private static func file(_ name: String, to path: String, size: Int64, sha256: String) -> File {
        File(
            path: path,
            url: URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models/\(name)")!,
            size: size,
            sha256: sha256
        )
    }
}

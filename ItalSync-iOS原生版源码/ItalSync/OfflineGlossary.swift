import Foundation

enum OfflineGlossary {
    static let defaultPacks: [GlossaryPack] = [
        GlossaryPack(
            id: "preset-academic",
            name: "意大利留学高频易错词",
            items: [
                GlossaryItem(italian: "appello", chinese: "考试场次"),
                GlossaryItem(italian: "esonero", chinese: "期中免考测验"),
                GlossaryItem(italian: "dispensa", chinese: "课程讲义"),
                GlossaryItem(italian: "tirocinio", chinese: "实习"),
                GlossaryItem(italian: "tesi di laurea", chinese: "毕业论文"),
                GlossaryItem(italian: "credito formativo", chinese: "学分 (CFU)"),
                GlossaryItem(italian: "ricevimento", chinese: "教授答疑时间"),
                GlossaryItem(italian: "elaborato", chinese: "课程论文作业"),
                GlossaryItem(italian: "binario", chinese: "站台"),
                GlossaryItem(italian: "tabellone", chinese: "电子时刻表大屏"),
                GlossaryItem(italian: "sportello", chinese: "服务窗口"),
                GlossaryItem(italian: "biglietteria", chinese: "售票处"),
                GlossaryItem(italian: "controllore", chinese: "检票员"),
                GlossaryItem(italian: "permesso di soggiorno", chinese: "居留证"),
                GlossaryItem(italian: "codice fiscale", chinese: "税号"),
                GlossaryItem(italian: "segreteria studenti", chinese: "学生秘书处")
            ]
        ),
        GlossaryPack(
            id: "preset-art-sculpture",
            name: "美院雕塑与艺术史",
            items: [
                GlossaryItem(italian: "marmo di Carrara", chinese: "卡拉拉大理石"),
                GlossaryItem(italian: "sbozzatura", chinese: "粗坯雕凿"),
                GlossaryItem(italian: "calco in gesso", chinese: "石膏翻模"),
                GlossaryItem(italian: "chiaroscuro", chinese: "明暗对照法"),
                GlossaryItem(italian: "prospettiva", chinese: "透视法"),
                GlossaryItem(italian: "bozzetto", chinese: "草图小稿"),
                GlossaryItem(italian: "affresco", chinese: "湿壁画"),
                GlossaryItem(italian: "composizione", chinese: "构图"),
                GlossaryItem(italian: "tavola", chinese: "图版展板"),
                GlossaryItem(italian: "scalpello", chinese: "凿子"),
                GlossaryItem(italian: "bassorilievo", chinese: "浅浮雕"),
                GlossaryItem(italian: "tutto tondo", chinese: "圆雕"),
                GlossaryItem(italian: "anatomia artistica", chinese: "艺术解剖学"),
                GlossaryItem(italian: "Rinascimento", chinese: "文艺复兴")
            ]
        ),
        GlossaryPack(
            id: "preset-arch-eng",
            name: "建筑与设计工程",
            items: [
                GlossaryItem(italian: "pianta", chinese: "平面图"),
                GlossaryItem(italian: "sezione", chinese: "剖面图"),
                GlossaryItem(italian: "prospetto", chinese: "立面图"),
                GlossaryItem(italian: "calcestruzzo armato", chinese: "钢筋混凝土"),
                GlossaryItem(italian: "rilievo", chinese: "测绘"),
                GlossaryItem(italian: "prototipo", chinese: "原型")
            ]
        )
    ]

    static func matchKeywords(in text: String, items: [GlossaryItem]) -> [String] {
        let lower = text.lowercased()
        var found: [String] = []
        for item in items {
            let key = item.italian.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard key.count >= 2 else { continue }
            if lower.contains(key) {
                found.append("\(item.italian) → \(item.chinese)")
                if found.count >= 6 { break }
            }
        }
        return found
    }

    static func exactOfflineHit(for text: String, direction: DirectionMode, items: [GlossaryItem]) -> String? {
        let cleaned = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: .punctuationCharacters)
            .lowercased()
        guard !cleaned.isEmpty else { return nil }
        for item in items {
            if direction == .itToZh && item.italian.lowercased() == cleaned {
                return item.chinese
            }
            if direction == .zhToIt && item.chinese.lowercased() == cleaned {
                return item.italian
            }
        }
        return nil
    }
}

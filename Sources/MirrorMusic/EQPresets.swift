import Foundation

/// Пресет эквалайзера: 10 полос плеера Яндекс Музыки (дБ) —
/// 60, 170, 310, 600 Гц, 1, 3, 6, 12, 14, 16 кГц.
///
/// Это не официальные настройки производителей (их кривые закрыты), а приближения
/// к узнаваемому характеру звучания: где у бренда обычно подчёркнут бас, середина, верх.
struct EQPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let note: String
    let gains: [Double]

    static let all: [EQPreset] = [
        EQPreset(id: "bo", name: "Bang & Olufsen",
                 note: "Тёплый и бархатный: плотный низ, мягкий верх",
                 gains: [3, 2.5, 1, 0, 0, -0.5, -1, -1.5, -2, -2]),
        EQPreset(id: "bose", name: "Bose",
                 note: "Глубокий бас и чуть приподнятый верх, середина спокойная",
                 gains: [5, 3.5, 1, -1, -1, 0, 1, 1.5, 1, 0.5]),
        EQPreset(id: "harman", name: "Harman (JBL, AKG)",
                 note: "Как кривая Harman: подъём низкого баса, ровная середина, мягкий верх",
                 gains: [5, 3, 0.5, 0, 0, 1, 0, -1, -1.5, -2]),
        EQPreset(id: "bw", name: "Bowers & Wilkins",
                 note: "Детальный: собранный бас и много воздуха наверху",
                 gains: [2.5, 1.5, 0, -0.5, -0.5, 0.5, 1.5, 2, 2, 1.5]),
        EQPreset(id: "sonos", name: "Sonos",
                 note: "Сбалансированный, с тонкомпенсацией на низах и верхах",
                 gains: [3, 1.5, 0, 0, 0, 0, 0.5, 1, 1, 1]),
        EQPreset(id: "devialet", name: "Devialet",
                 note: "Мощный и плотный бас, чёткий и яркий верх",
                 gains: [5, 4, 1, 0, 0, 0.5, 1, 1.5, 1.5, 1]),
        EQPreset(id: "beats", name: "Beats",
                 note: "Много баса, середина отодвинута",
                 gains: [7, 5, 2, -0.5, -1, 0, 0.5, 1, 0.5, 0]),
        EQPreset(id: "marshall", name: "Marshall",
                 note: "Рок: выдвинутая середина, гитары и вокал вперёд",
                 gains: [3, 2, 1, 1, 1.5, 2, 1, 0.5, 0, 0]),
        EQPreset(id: "apple", name: "Apple (HomePod)",
                 note: "Мягкий: немного баса, гладкий верх",
                 gains: [3, 2, 0.5, 0, 0, 0, 0.5, 0.5, 0, 0]),
        EQPreset(id: "sennheiser", name: "Sennheiser",
                 note: "Студийный: почти ровный, чуть тёплый, без резкости",
                 gains: [1, 1, 0.5, 0, 0, 0.5, -0.5, -1, -1, -1.5]),
        EQPreset(id: "kef", name: "KEF",
                 note: "Точный и ровный, с лёгким воздухом наверху",
                 gains: [1, 0.5, 0, 0, 0, 0, 0, 0.5, 0.5, 0.5]),
    ]

    static func byId(_ id: String?) -> EQPreset? {
        guard let id, !id.isEmpty else { return nil }
        return all.first { $0.id == id }
    }
}

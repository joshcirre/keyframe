import AudioToolbox

/// A maker can publish one sound under the same name as both an Audio Effect
/// and a Music Effect. Keep the original name for loading, saving and search.
/// Only the labels need a qualifier, even when a filter hides the other row.
struct EffectVariants {
    private struct Title: Hashable {
        let name: String
        let maker: String
    }

    private let pairs: Set<Title>

    init(_ effects: [(name: String, maker: String, type: OSType)] = []) {
        var audio = Set<Title>()
        var music = Set<Title>()
        for effect in effects {
            let title = Title(name: effect.name, maker: effect.maker)
            switch effect.type {
            case kAudioUnitType_Effect: audio.insert(title)
            case kAudioUnitType_MusicEffect: music.insert(title)
            default: continue
            }
        }
        pairs = audio.intersection(music)
    }

    func title(_ name: String, maker: String, type: OSType) -> String {
        guard pairs.contains(Title(name: name, maker: maker)) else { return name }
        switch type {
        case kAudioUnitType_Effect: return "\(name) · Audio effect"
        case kAudioUnitType_MusicEffect: return "\(name) · Music effect"
        default: return name
        }
    }
}

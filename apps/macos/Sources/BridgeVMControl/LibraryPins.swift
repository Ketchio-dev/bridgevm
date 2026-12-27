import Foundation

extension LibraryModel {
    // A workspace preference, not part of vm.json or the inventory used at startup.
    private var pinsKey: String { "pinnedVMs " + rootURL.standardizedFileURL.path }

    var pinnedSlugs: Set<String> {
        Set(pinDefaults.stringArray(forKey: pinsKey) ?? [])
    }

    func setPinned(_ pinned: Bool, for config: VMConfig) {
        var slugs = pinnedSlugs
        guard pinned != slugs.contains(config.slug) else { return }
        if pinned { slugs.insert(config.slug) } else { slugs.remove(config.slug) }
        if slugs.isEmpty { pinDefaults.removeObject(forKey: pinsKey) }
        else { pinDefaults.set(Array(slugs), forKey: pinsKey) }
        objectWillChange.send()
    }
}

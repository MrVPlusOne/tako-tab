import Foundation

/// File overview:
/// Which keyboard input sources compose Chinese from pinyin keys, so pinyin suggestions run only
/// there. The general "composing" test (`CompositionInputModeClassifier`) also covers Japanese,
/// Korean and others whose keys mean something else entirely, so pinyin suggestions keep to a list.
///
/// Matched by prefix on the input source ID and input mode ID TIS reports (`KeyboardInputSourceMonitor`
/// logs both whenever the selection changes, so a missing input method can be added from the log).
nonisolated enum PinyinInputSources {
    static let prefixes = [
        // WeChat input method (WeType).
        "com.tencent.inputmethod.wetype",
        // Sogou, Baidu and QQ pinyin.
        "com.sogou.inputmethod",
        "com.baidu.inputmethod",
        "com.tencent.inputmethod.QQInput"
    ]

    static func isPinyin(sourceID: String?, inputModeID: String?) -> Bool {
        [sourceID, inputModeID].compactMap { $0 }.contains { id in
            // SCIM also contains Wubi and stroke input. Only its pinyin and double-pinyin modes
            // share this key grammar.
            id == "com.apple.inputmethod.SCIM.ITABC" || id == "com.apple.inputmethod.SCIM.Shuangpin"
                || prefixes.contains { id.hasPrefix($0) }
        }
    }
}

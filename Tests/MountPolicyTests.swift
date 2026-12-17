import Foundation

@main
enum MountPolicyTests {
    static func main() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let uuid = UUID().uuidString
        let offline = UUID().uuidString
        let path = home + "/Volume " + UUID().uuidString
        let text = "# 已保存的卷\n\(uuid.lowercased()):\(path)\n\(offline):\(path)2\n"
        let policy = try MountPolicy(configuration: text)
        precondition(policy.uid == getuid() && policy.home == home &&
            policy.targets == [uuid: path, offline: path + "2"], "snapshot includes offline mappings")
        let changed = try MountPolicy(configuration: text.replacingOccurrences(of: path, with: path + "A"))
        precondition(policy != changed, "confirmation must be tied to the saved targets")
        for invalid in ["", "# only", "garbage", text + "extra", text + "\(uuid):\(path)3",
                        "\(uuid):\(home)", "\(uuid):/tmp/outside", "\(uuid):\(path)\n\(offline):\(path)"] {
            precondition((try? MountPolicy(configuration: invalid)) == nil, "never approve partial or ambiguous input")
        }
        print("PASS: authorization snapshots include only explicit, unambiguous mappings below the user's home")
    }
}

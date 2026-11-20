import Foundation
import VaultCore

func usage() -> Never {
    let msg = """
    vault-cli — encrypt and decrypt Vault secret bundles.

    USAGE:
      vault-cli encrypt -i <input.json> -o <output.vault> [-p <passphrase>]
      vault-cli decrypt -i <input.vault> -o <output.json>  [-p <passphrase>]
      vault-cli inspect -i <input.vault> [-p <passphrase>]

    Options:
      -i, --input <path>    Input file. Use '-' for stdin.
      -o, --output <path>   Output file. Use '-' for stdout.
      -p, --passphrase <s>  Passphrase. If omitted, prompts on TTY (preferred).

    JSON format (encrypt input / decrypt output):
      [{"account":"githubToken","value":"ghp_xxx"}, ...]

    Examples:
      vault-cli encrypt -i secrets.json -o team.vault
      vault-cli decrypt -i team.vault -o /dev/stdout | jq .
      cat secrets.json | vault-cli encrypt -i - -o team.vault -p hunter2
    """
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(2)
}

func die(_ s: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(("vault-cli: " + s + "\n").data(using: .utf8)!)
    exit(code)
}

func readArg(_ flags: [String], from args: inout [String]) -> String? {
    for f in flags {
        if let i = args.firstIndex(of: f), i + 1 < args.count {
            let v = args[i + 1]
            args.removeSubrange(i...(i + 1))
            return v
        }
    }
    return nil
}

func promptPassphrase(_ prompt: String) -> String {
    guard isatty(STDIN_FILENO) != 0 else {
        die("passphrase required (-p) when not running on a TTY")
    }
    if let cstr = getpass(prompt) { return String(cString: cstr) }
    die("could not read passphrase")
}

func readInput(_ path: String) -> Data {
    if path == "-" { return FileHandle.standardInput.readDataToEndOfFile() }
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
        die("cannot read input: \(path)")
    }
    return d
}

func writeOutput(_ path: String, _ data: Data) {
    if path == "-" || path == "/dev/stdout" {
        FileHandle.standardOutput.write(data)
        return
    }
    do { try data.write(to: URL(fileURLWithPath: path)) }
    catch { die("cannot write output \(path): \(error.localizedDescription)") }
}

var args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { usage() }
args.removeFirst()

switch cmd {
case "encrypt":
    guard let input = readArg(["-i", "--input"], from: &args) else { usage() }
    guard let output = readArg(["-o", "--output"], from: &args) else { usage() }
    let pass = readArg(["-p", "--passphrase"], from: &args) ?? promptPassphrase("Passphrase: ")
    let raw = readInput(input)
    let items: [SecretBundle.Item]
    do { items = try JSONDecoder().decode([SecretBundle.Item].self, from: raw) }
    catch { die("input is not a JSON array of {account,value}: \(error.localizedDescription)") }
    do {
        let bundle = try SecretBundle.encrypt(items: items, passphrase: pass)
        writeOutput(output, bundle)
        FileHandle.standardError.write("encrypted \(items.count) item\(items.count == 1 ? "" : "s") → \(output)\n".data(using: .utf8)!)
    } catch { die(error.localizedDescription) }

case "decrypt":
    guard let input = readArg(["-i", "--input"], from: &args) else { usage() }
    guard let output = readArg(["-o", "--output"], from: &args) else { usage() }
    let pass = readArg(["-p", "--passphrase"], from: &args) ?? promptPassphrase("Passphrase: ")
    let blob = readInput(input)
    do {
        let items = try SecretBundle.decrypt(data: blob, passphrase: pass)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(items)
        writeOutput(output, data)
        FileHandle.standardError.write("decrypted \(items.count) item\(items.count == 1 ? "" : "s")\n".data(using: .utf8)!)
    } catch { die(error.localizedDescription) }

case "inspect":
    guard let input = readArg(["-i", "--input"], from: &args) else { usage() }
    let blob = readInput(input)
    if let env = try? JSONDecoder().decode(SecretBundle.Envelope.self, from: blob) {
        print("file:       \(input)")
        print("size:       \(blob.count) bytes")
        print("version:    \(env.v)")
        print("kdf:        \(env.kdf)")
        print("iterations: \(env.iter)")
        print("salt:       \(env.salt.prefix(12))…  (\(Data(base64Encoded: env.salt)?.count ?? 0) bytes)")
        if let pass = readArg(["-p", "--passphrase"], from: &args) {
            do {
                let items = try SecretBundle.decrypt(data: blob, passphrase: pass)
                print("contents:   \(items.count) item\(items.count == 1 ? "" : "s")")
                for it in items { print("  - \(it.account)") }
            } catch { die(error.localizedDescription) }
        }
    } else { die("file is not a valid vault bundle") }

case "-h", "--help", "help":
    usage()

default:
    die("unknown command: \(cmd)")
}

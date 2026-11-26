import Foundation
import XCTest
@testable import Lit_Loop

final class PythonExampleTests: XCTestCase {
    func testGeneratedPythonRoundTripsLocalPathsWithoutLoadingWeights() throws {
        for (id, kind) in [("clef-flash-4bit-mlx", MLXModelKind.decision), ("embeddinggemma-2-bf16-mlx", .embedding)] {
            for path in ["/Volumes/Équipe 🚀/Sam's \"MLX\" Models/weights", "/Volumes/Test/a\\b\tc\nd"] {
                let record = try JSONSerialization.data(withJSONObject: [
                    "file": URL(filePath: path, directoryHint: .isDirectory).absoluteString,
                    "id": UUID().uuidString, "catalogID": id, "recordedKind": kind.rawValue,
                ])
                let local = try JSONDecoder().decode(LocalModel.self, from: record)
                let example = try XCTUnwrap(ModelPythonExample(local))
                // Parse the complete script and evaluate only its Python path literal.
                let parser = """
                import ast, sys
                from pathlib import Path
                tree = ast.parse(sys.stdin.buffer.read().decode("utf-8"))
                folder = next(n for n in tree.body if isinstance(n, ast.Assign)
                              and any(isinstance(t, ast.Name) and t.id == "folder" for t in n.targets))
                actual = Path(ast.literal_eval(folder.value.args[0]))
                assert actual == Path(sys.argv[1]), (actual, sys.argv[1])
                """
                let python = Process(), input = Pipe()
                python.executableURL = URL(filePath: "/usr/bin/python3")
                python.arguments = ["-I", "-c", parser, path]
                python.standardInput = input
                try python.run()
                try input.fileHandleForWriting.write(contentsOf: Data(example.code.utf8))
                try input.fileHandleForWriting.close()
                python.waitUntilExit()
                XCTAssertEqual(python.terminationStatus, 0)
                XCTAssertTrue(example.packages.contains("mlx==0.32.3"))
                XCTAssertFalse(local.isAvailable)
            }
        }
    }


    func testTerminalLauncherPassesModelCodeAndPathsAsArguments() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        // Use a stand-in interpreter for the architecture probe so this checks shell
        // quoting and argument boundaries without installing packages or loading weights.
        let python = root.appending(path: "python3.12")
        try "#!/bin/sh\nif [ \"$2\" = '-c' ]; then exit 0; fi\nexec /usr/bin/python3 \"$@\"\n".write(to: python, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
        let helper = root.appending(path: "check 'arguments'.py")
        try "import json, sys\nfrom pathlib import Path\nPath(sys.argv[1]).write_text(json.dumps(sys.argv[2:]))".write(to: helper, atomically: true, encoding: .utf8)
        for kind in [MLXModelKind.embedding, .decision] {
            let modelURL = root.appending(path: "Sam's $HOME; \"重み\"")
            let data = try JSONSerialization.data(withJSONObject: ["id": UUID().uuidString, "file": modelURL.absoluteString, "recordedKind": kind.rawValue])
            let model = try JSONDecoder().decode(LocalModel.self, from: data)
            let example = try XCTUnwrap(ModelPythonExample(model))
            let script = root.appending(path: "start.command")
            let captured = root.appending(path: "captured 'args'")
            try example.launchScript(helper: helper, support: captured).write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(filePath: "/bin/zsh")
            process.arguments = [script.path]
            process.environment = ["HOME": root.path, "PATH": root.path + ":/usr/bin:/bin"]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: captured)),
                           [model.libraryName, example.code] + example.requirements)
            XCTAssertFalse(manager.fileExists(atPath: script.path))
        }
        XCTAssertNotNil(Bundle.main.url(forResource: "start-model", withExtension: "py"))
    }


    func testRecommendationsArePinnedPickerModels() {
        let recommended = CatalogModel.all.filter(\.recommendedForPicker)
        XCTAssertEqual(Set(recommended.map(\.id)), CatalogModel.recommendedPickerIDs)
        XCTAssertEqual(recommended.count, 3)
        XCTAssertTrue(recommended.allSatisfy { $0.kind.supportsChat && $0.variant == "4-bit" && $0.revision.count == 40 })
        XCTAssertTrue(CatalogModel.all.filter { $0.kind.usesExternalRuntime }.allSatisfy { !$0.recommendedForPicker })
    }
}

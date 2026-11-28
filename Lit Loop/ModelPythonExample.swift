import SwiftUI

struct ModelPythonExample: Identifiable {
    let local: LocalModel
    var id: UUID { local.id }

    init?(_ local: LocalModel) {
        guard local.kind == .decision || local.kind == .embedding else { return nil }
        self.local = local
    }

    static let folderHelp = "Reconnect the drive, then refresh the library. If the folder moved, use Import Folder… to locate it."

    var requirements: [String] {
        let common = ["mlx==0.32.3", "transformers==5.18.0"]
        if local.kind == .decision {
            return common + ["mlx-lm==0.32.0", "mlx-vlm==0.7.4", "huggingface-hub>=1.31,<3"]
        }
        return common + ["mlx-vlm @ git+https://github.com/Blaizzy/mlx-vlm.git@3d87e88402f307efbf68e568971aa887ee7d9ed0"]
    }

    var packages: String {
        "python -m pip install " + requirements.map { "\"\($0)\"" }.joined(separator: " ")
    }

    // Keep the path readable in the editor and generate a valid Python string literal.
    private static func pathLiteral(_ path: String) -> String {
        var literal = "\""
        for scalar in path.unicodeScalars {
            switch scalar {
            case "\"": literal += "\\\""
            case "\\": literal += "\\\\"
            case "\n": literal += "\\n"
            case "\r": literal += "\\r"
            case "\t": literal += "\\t"
            case _ where scalar.value < 32 || (127...159).contains(scalar.value):
                literal += String(format: "\\x%02x", scalar.value)
            default: literal.unicodeScalars.append(scalar)
            }
        }
        return literal + "\""
    }

    var code: String {
        let location = Self.pathLiteral(local.file.path(percentEncoded: false))
        let setup = """
        import os
        from pathlib import Path

        os.environ["HF_HUB_OFFLINE"] = "1"
        folder = Path(\(location))
        if not folder.is_dir():
            raise FileNotFoundError(folder)
        """

        if local.kind == .decision {
            guard let file = CatalogModel.all.first(where: { $0.kind == .decision })?.files.first(where: { $0.name == "clef_mlx.py" }),
                  case .sha256(let digest) = file.checksum else { return "raise RuntimeError('Missing Clef loader checksum')" }
            return setup + "\n\n" + """
            from hashlib import sha256
            from runpy import run_path
            from tempfile import NamedTemporaryFile

            source = (folder / "clef_mlx.py").read_bytes()
            if sha256(source).hexdigest() != "\(digest)":
                raise ValueError("Use the Clef loader from the revision in Lit Loop’s catalog.")
            with NamedTemporaryFile(suffix=".py") as loader:
                loader.write(source)
                loader.flush()
                load = run_path(loader.name)["load"]
            model = load(folder)
            result = model.systemone({
                "model": "clef-flash",
                "state": "My order arrived, but the invoice shows two charges.",
                "questions": {
                    "team": {
                        "type": "choice",
                        "instructions": "Which team should reply?",
                        "criteria": {"billing": "Charges and invoices", "shipping": "Deliveries and tracking"},
                    }
                },
            })
            for choice, probability in result["answers"]["team"]["probabilities"].items():
                print(f"{choice}: {probability:.1%}")
            """
        }
        return setup + "\n\n" + """
        import mlx.core as mx
        from mlx_vlm.embedding_loader import load_embedding_model
        from transformers import AutoTokenizer

        model = load_embedding_model(folder)
        tokenizer = AutoTokenizer.from_pretrained(str(folder), local_files_only=True)
        texts = [
            "task: search result | query: When are library books due?",
            "title: Borrowing | text: Library books are due three weeks after checkout.",
        ]
        tokens = tokenizer(texts, padding=True, return_tensors="np")
        vectors = model(**{key: mx.array(value) for key, value in tokens.items()}).text_embeds
        # The model returns unit-length vectors, so their dot product is cosine similarity.
        similarity = (vectors[0] @ vectors[1]).item()
        print(f"Cosine similarity: {similarity:.4f}")
        """
    }
    @MainActor
    func startInTerminal() async throws {
        guard local.isAvailable else { throw LoopError(Self.folderHelp) }
        guard let helper = Bundle.main.url(forResource: "start-model", withExtension: "py") else {
            throw LoopError("The Python launcher is unavailable.")
        }
        try await TerminalCommand.open(launchScript(helper: helper, support: LoopPaths.support))
    }

    func launchScript(helper: URL, support: URL) -> String {
        let arguments = [helper.path, support.path, local.libraryName, code] + requirements
        let quoted = arguments.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return """
        #!/bin/zsh -l
        /bin/rm -f -- "$0"
        cd "$HOME" || exit 1
        export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
        for python in python3.12 python3.11 python3.13 python3; do
            if command -v "$python" >/dev/null && "$python" -I -c 'import platform,sys;sys.exit(not (platform.machine()=="arm64" and sys.version_info >= (3,11)))'; then
                exec "$python" -I \(quoted.joined(separator: " "))
            fi
        done
        echo 'Install Python 3.11 or later for Apple silicon, then choose Start again.'
        exit 1
        """
    }


}

struct PythonExampleAction: View {
    let available: Bool
    let action: () -> Void

    var body: some View {
        Button("Build a Python example…", systemImage: "curlybraces", action: action)
            .disabled(!available)
            .help(available ? "Build sample code for this local model folder." : ModelPythonExample.folderHelp)
    }
}

struct PythonExampleSheet: View {
    let example: ModelPythonExample
    let available: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(example.local.libraryName).font(.title2.bold())
            Text("Python example").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Packages · Python 3.11 or later").font(.headline)
                    Text("Run this command in a separate Python environment for this model.")
                    codeBlock(example.packages)
                    Text("Example").font(.headline)
                    codeBlock(example.code)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 6)
            }
            if !available { Text(ModelPythonExample.folderHelp).foregroundStyle(.secondary) }
            HStack {
                Button(copied ? "Copied" : "Copy Code", systemImage: "doc.on.doc") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    copied = pasteboard.setString(example.code, forType: .string)
                }
                .disabled(!available)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(idealWidth: 620, idealHeight: 500)
        .frame(minWidth: 460, minHeight: 320)
    }

    private func codeBlock(_ code: String) -> some View {
        Text(verbatim: code)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: .rect(cornerRadius: 8))
    }
}

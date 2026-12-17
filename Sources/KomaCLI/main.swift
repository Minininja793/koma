import Foundation

private func printUsage() {
    print(
        """
        koma-cli — Koma headless Metal photo studio CLI

        Usage:
          koma-cli <subcommand> [options]

        Subcommands:
          list <folder>              List photos in folder with RAW+JPEG pairing and sidecar status
          inspect <photo>            Inspect EXIF, Fujifilm MakerNotes, and sidecar state
          analyze <photo>            Compute GPU histogram, clipping metrics, and dominant colors
          render <photo> -o <out>    Render a fast preview image with recipe overrides
          export <photo> -o <out>    Export full-resolution JPEG, PNG, 16-bit TIFF, or HEIC
          profiles                   List available Film Simulation .cube LUT profiles
          import-luts <path...>      Import official Fujifilm F-Log/F-Log2/F-Log2C LUTs (.zip / folder / .cube)
          bench <photo>              Run M2 decode, GPU grade+histogram, and export benchmark
        """
    )
}

func runCLI() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let subcommand = args.first else {
        printUsage()
        return 1
    }

    if subcommand == "--help" || subcommand == "-h" || subcommand == "help" {
        printUsage()
        return 0
    }

    let rest = Array(args.dropFirst())
    do {
        switch subcommand {
        case "list":
            return try CoreCommands.runList(rest)
        case "inspect":
            return try CoreCommands.runInspect(rest)
        case "profiles":
            return try CoreCommands.runProfiles(rest)
        case "import-luts":
            return try CoreCommands.runImportLuts(rest)
        case "analyze":
            return try GPUCommands.runAnalyze(rest)
        case "render":
            return try GPUCommands.runRender(rest)
        case "export":
            return try GPUCommands.runExport(rest)
        case "bench":
            return try GPUCommands.runBench(rest)
        default:
            throw CLIError.unknownCommand(subcommand)
        }
    } catch {
        printStderr("Error: \(error.localizedDescription)")
        return 1
    }
}

exit(runCLI())

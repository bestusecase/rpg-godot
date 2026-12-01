using System.Collections.Generic;

namespace Launcher.Core
{
    // A validated engine manifest: the exact build the repository declares.
    // Constructed only by EngineManifestReader after every field has passed
    // schema, URL, version, checksum, size, and file-name validation.
    public sealed class EngineManifest
    {
        internal EngineManifest(
            int schemaVersion,
            EngineVersion engineVersion,
            string url,
            string sha256,
            long byteSize,
            string editorExecutable,
            string consoleExecutable)
        {
            SchemaVersion = schemaVersion;
            EngineVersion = engineVersion;
            Url = url;
            Sha256 = sha256;
            ByteSize = byteSize;
            EditorExecutable = editorExecutable;
            ConsoleExecutable = consoleExecutable;
            ExpectedEntries = new[] { editorExecutable, consoleExecutable };
        }

        public int SchemaVersion { get; private set; }
        public EngineVersion EngineVersion { get; private set; }
        public string Url { get; private set; }
        public string Sha256 { get; private set; }
        public long ByteSize { get; private set; }
        public string EditorExecutable { get; private set; }
        public string ConsoleExecutable { get; private set; }
        public IReadOnlyList<string> ExpectedEntries { get; private set; }
    }
}

import FSKit

@main
struct MacFloppyExtension: UnaryFileSystemExtension {
    var fileSystem: FSUnaryFileSystem & FSUnaryFileSystemOperations {
        MacFloppyFileSystem()
    }
}

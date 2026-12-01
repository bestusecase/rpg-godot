using System;
using Xunit;

namespace Launcher.Core.Tests
{
    // RepositoryFolderPath centralizes the folder validation that used to be copied
    // through the clone, open-folder, update, and status paths. These tests pin
    // which saved and picked folders stay accepted so the refactor does not
    // change what the co-developer can choose.
    public sealed class RepositoryFolderPathTests
    {
        [Theory]
        [InlineData(@"C:\Projects\rpg-godot")]
        [InlineData(@"D:\Dev\rpg-godot")]
        [InlineData(@"\\server\share\rpg-godot")]
        [InlineData("/home/friend/rpg-godot")]
        public void TryCreate_AcceptsRootedAbsoluteFolders(string text)
        {
            RepositoryFolderPath path;

            Assert.True(RepositoryFolderPath.TryCreate(text, out path));
            Assert.Equal(text, path.Value);
            Assert.Equal(text, path.ToString());
        }

        [Fact]
        public void TryCreate_TrimsSurroundingWhitespace()
        {
            RepositoryFolderPath path;

            Assert.True(RepositoryFolderPath.TryCreate(@"  C:\Projects\rpg-godot  ", out path));
            Assert.Equal(@"C:\Projects\rpg-godot", path.Value);
        }

        [Theory]
        [InlineData(null)]
        [InlineData("")]
        [InlineData("   ")]
        [InlineData("rpg-godot")]
        [InlineData(@"Projects\rpg-godot")]
        [InlineData("not-a-path")]
        [InlineData("C:")]
        public void TryCreate_RejectsEmptyAndRelativeFolders(string text)
        {
            RepositoryFolderPath path;

            Assert.False(RepositoryFolderPath.TryCreate(text, out path));
            Assert.Null(path);
        }

        [Theory]
        [InlineData("C:\\Bad\nPath")]
        [InlineData("C:\\Bad\rPath")]
        [InlineData("C:\\Bad\0Path")]
        public void TryCreate_RejectsControlCharacters(string text)
        {
            RepositoryFolderPath path;

            Assert.False(RepositoryFolderPath.TryCreate(text, out path));
            Assert.Null(path);
        }

        [Fact]
        public void Parse_ThrowsAndNamesTheInvalidFolder()
        {
            FormatException failure = Assert.Throws<FormatException>(
                delegate { RepositoryFolderPath.Parse("rpg-godot"); });

            Assert.Contains("rpg-godot", failure.Message);
        }

        [Fact]
        public void Equality_IsCaseInsensitiveLikeTheWindowsFilesystem()
        {
            RepositoryFolderPath lower = RepositoryFolderPath.Parse(@"c:\projects\rpg-godot");
            RepositoryFolderPath upper = RepositoryFolderPath.Parse(@"C:\Projects\RPG-Godot");

            Assert.True(lower == upper);
            Assert.False(lower != upper);
            Assert.True(lower.Equals(upper));
            Assert.Equal(lower.GetHashCode(), upper.GetHashCode());
            Assert.NotEqual(lower, RepositoryFolderPath.Parse(@"D:\Dev\rpg-godot"));
        }
    }
}

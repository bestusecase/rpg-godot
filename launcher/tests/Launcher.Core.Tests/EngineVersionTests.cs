using System;
using Xunit;

namespace Launcher.Core.Tests
{
    // EngineVersion is the one place major.minor.patch text becomes something
    // the launcher can compare and turn into a cache folder. These tests pin
    // the manifest shape, the engine banner extraction, numeric ordering, and
    // the manifest integration that replaces the old ad-hoc regex checks.
    public sealed class EngineVersionTests
    {
        [Fact]
        public void Parse_ExposesEachComponentAndKeepsManifestText()
        {
            EngineVersion version = EngineVersion.Parse(" 4.7.2 ");

            Assert.Equal(4, version.Major);
            Assert.Equal(7, version.Minor);
            Assert.Equal(2, version.Patch);
            Assert.Equal("4.7.2", version.ToString());
        }

        [Theory]
        [InlineData(null)]
        [InlineData("")]
        [InlineData("   ")]
        [InlineData("4")]
        [InlineData("4.7")]
        [InlineData("4.7.2.1")]
        [InlineData("latest")]
        [InlineData("v4.7.2")]
        [InlineData("4.7.x")]
        [InlineData("4..2")]
        [InlineData("4.7.2 stable")]
        [InlineData("../4.7.2")]
        [InlineData(@"..\4.7.2")]
        [InlineData(@"C:\4.7.2")]
        [InlineData("4.7.2/../../Windows")]
        public void TryParse_RejectsAnythingThatIsNotAManifestVersion(string text)
        {
            EngineVersion version;

            Assert.False(EngineVersion.TryParse(text, out version));
            Assert.Null(version);
        }

        [Fact]
        public void TryParse_RejectsComponentsThatOverflowAnInteger()
        {
            EngineVersion version;

            Assert.False(EngineVersion.TryParse("999999999999.7.2", out version));
        }

        [Fact]
        public void Parse_ThrowsAndNamesTheInvalidText()
        {
            FormatException failure = Assert.Throws<FormatException>(
                delegate { EngineVersion.Parse("not-a-version"); });

            Assert.Contains("not-a-version", failure.Message);
        }

        [Fact]
        public void TryParseToolOutput_ExtractsTheVersionFromTheEngineBanner()
        {
            EngineVersion version;

            Assert.True(EngineVersion.TryParseToolOutput(
                "4.7.2.stable.official.[96d4f267e]", out version));
            Assert.Equal(EngineVersion.Parse("4.7.2"), version);

            Assert.True(EngineVersion.TryParseToolOutput(
                "Godot Engine v4.8.0.stable.official (c) 2007-2026", out version));
            Assert.Equal(EngineVersion.Parse("4.8.0"), version);
        }

        [Theory]
        [InlineData(null)]
        [InlineData("")]
        [InlineData("   ")]
        [InlineData("Godot Engine")]
        [InlineData("4.7")]
        [InlineData("no digits here")]
        public void TryParseToolOutput_RejectsOutputWithoutAVersion(string output)
        {
            EngineVersion version;

            Assert.False(EngineVersion.TryParseToolOutput(output, out version));
            Assert.Null(version);
        }

        [Fact]
        public void CompareTo_OrdersEveryComponentNumerically()
        {
            EngineVersion older = EngineVersion.Parse("4.7.2");
            EngineVersion newer = EngineVersion.Parse("4.8.0");
            EngineVersion newerPatch = EngineVersion.Parse("4.7.10");

            Assert.True(older.CompareTo(newer) < 0);
            Assert.True(newer.CompareTo(older) > 0);
            Assert.True(older < newer);
            Assert.True(newer > older);
            Assert.True(older <= newer);
            Assert.True(newer >= older);
            Assert.True(older < newerPatch);
            Assert.True(newerPatch < newer);
            Assert.Equal(0, older.CompareTo(EngineVersion.Parse("4.7.2")));
        }

        [Fact]
        public void Equality_UsesTheParsedComponentsAndHasAStableHash()
        {
            EngineVersion left = EngineVersion.Parse("4.7.2");
            EngineVersion right = EngineVersion.Parse("04.07.002");
            EngineVersion other = EngineVersion.Parse("4.8.0");

            Assert.True(left == right);
            Assert.False(left != right);
            Assert.True(left.Equals(right));
            Assert.Equal(left.GetHashCode(), right.GetHashCode());
            Assert.NotEqual(left, other);
            Assert.True(left != other);
        }

        [Fact]
        public void ManifestParsing_UsesTheTypedVersionAndStillRejectsBadShapes()
        {
            EngineManifest manifest = EngineManifestReader.Parse(TestFixtures.Manifest());

            Assert.Equal(EngineVersion.Parse("4.7.2"), manifest.EngineVersion);
            Assert.Equal("4.7.2", manifest.EngineVersion.ToString());

            ManifestException traversal = Assert.Throws<ManifestException>(
                delegate { EngineManifestReader.Parse(TestFixtures.Manifest(version: "../4.7.2")); });
            Assert.Contains("invalid engine version", traversal.Message);

            ManifestException malformed = Assert.Throws<ManifestException>(
                delegate { EngineManifestReader.Parse(TestFixtures.Manifest(version: "latest")); });
            Assert.Contains("major.minor.patch", malformed.Message);
        }

        [Fact]
        public void InstallPath_IsTheCacheFolderForTheValidatedVersionOnly()
        {
            FakeFileSystemPort fileSystem = new FakeFileSystemPort();

            string installPath = fileSystem.EngineInstallPath(EngineVersion.Parse("4.8.0"));

            Assert.Equal(
                @"C:\Users\friend\AppData\Local\RPG.Godot.Launcher\engines\4.8.0",
                installPath);
            Assert.DoesNotContain("..", installPath);
        }
    }
}

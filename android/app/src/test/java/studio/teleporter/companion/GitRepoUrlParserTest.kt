package studio.teleporter.companion

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import studio.teleporter.companion.data.gitreleases.GitRepoUrlParser
import studio.teleporter.companion.sync.GitProviderKind

class GitRepoUrlParserTest {
    @Test
    fun parsesOwnerRepoShorthandAndSupportedGitHosts() {
        val gh = GitRepoUrlParser.parse("teleporter-studio/fixture-app")!!
        assertEquals(GitProviderKind.GITHUB, gh.provider)
        assertEquals("teleporter-studio", gh.owner)
        assertEquals("fixture-app", gh.repo)
        assertEquals("https://github.com/teleporter-studio/fixture-app", gh.canonicalUrl)
        assertEquals(true, gh.isSupportedInV1)

        val ghe = GitRepoUrlParser.parse("https://enterprise.github.com/my-org/my-app")!!
        assertEquals(GitProviderKind.GITHUB, ghe.provider)
        assertEquals(false, ghe.isSupportedInV1)

        val gl = GitRepoUrlParser.parse("https://gitlab.com/my-org/my-app.git")!!
        assertEquals(GitProviderKind.GITLAB, gl.provider)
        assertEquals("my-app", gl.repo)
        assertEquals(false, gl.isSupportedInV1)

        val cb = GitRepoUrlParser.parse("https://codeberg.org/alice/app/releases")!!
        assertEquals(GitProviderKind.GITEA, cb.provider)
        assertEquals("codeberg.org", cb.host)
        assertEquals(false, cb.isSupportedInV1)

        assertNull(GitRepoUrlParser.parse("http://github.com/insecure/repo"))
        assertNull(GitRepoUrlParser.parse("invalid-input"))
    }
}

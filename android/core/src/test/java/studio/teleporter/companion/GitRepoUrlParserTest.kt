package studio.teleporter.companion

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import studio.teleporter.companion.domain.model.GitProvider
import studio.teleporter.companion.gitreleases.GitRepoUrlParser

class GitRepoUrlParserTest {
    @Test
    fun parsesOwnerRepoShorthandAndSupportedGitHosts() {
        val gh = GitRepoUrlParser.parse("teleporter-studio/fixture-app")!!
        assertEquals(GitProvider.GITHUB, gh.provider)
        assertEquals("teleporter-studio", gh.owner)
        assertEquals("fixture-app", gh.repo)
        assertEquals("https://github.com/teleporter-studio/fixture-app", gh.canonicalUrl)
        assertEquals(true, gh.isSupportedInV1)

        val ghe = GitRepoUrlParser.parse("https://enterprise.github.com/my-org/my-app")!!
        assertEquals(GitProvider.GITHUB, ghe.provider)
        assertEquals(false, ghe.isSupportedInV1)

        val gl = GitRepoUrlParser.parse("https://gitlab.com/my-org/my-app.git")!!
        assertEquals(GitProvider.GITLAB, gl.provider)
        assertEquals("my-app", gl.repo)
        assertEquals(false, gl.isSupportedInV1)

        val cb = GitRepoUrlParser.parse("https://codeberg.org/alice/app/releases")!!
        assertEquals(GitProvider.GITEA, cb.provider)
        assertEquals("codeberg.org", cb.host)
        assertEquals(false, cb.isSupportedInV1)

        assertNull(GitRepoUrlParser.parse("http://github.com/insecure/repo"))
        assertNull(GitRepoUrlParser.parse("invalid-input"))
    }
}

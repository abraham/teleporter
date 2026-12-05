package studio.teleporter.companion.gitreleases

import java.net.URI
import studio.teleporter.companion.domain.model.GitProvider

data class ParsedGitRepo(
    val provider: GitProvider,
    val host: String,
    val owner: String,
    val repo: String,
    val canonicalUrl: String,
) {
    val id: String
        get() = "${provider.name.lowercase()}-${owner.lowercase()}-${repo.lowercase()}"

    val isSupportedInV1: Boolean
        get() = provider == GitProvider.GITHUB && host == "github.com"
}

object GitRepoUrlParser {
    const val UNSUPPORTED_NON_GITHUB_MESSAGE =
        "Only github.com repositories are supported in v1. GitLab, Gitea/Codeberg, and GitHub Enterprise are planned for a future release."

    private val SLUG_REGEX = Regex("^[A-Za-z0-9._-]+$")

    fun parse(input: String): ParsedGitRepo? {
        val trimmed = input.trim()
        if (trimmed.isEmpty()) return null

        if (!trimmed.contains("://")) {
            val cleaned = trimmed.trim('/').removeSuffix(".git")
            val parts = cleaned.split('/')
            if (parts.size != 2 || !isValidSlug(parts[0]) || !isValidSlug(parts[1])) return null
            return ParsedGitRepo(
                provider = GitProvider.GITHUB,
                host = "github.com",
                owner = parts[0],
                repo = parts[1],
                canonicalUrl = "https://github.com/${parts[0]}/${parts[1]}",
            )
        }

        val uri = runCatching { URI(trimmed) }.getOrNull() ?: return null
        if (!uri.scheme.equals("https", ignoreCase = true)) return null
        val host = uri.host?.lowercase()?.takeIf { it.isNotBlank() } ?: return null
        val segments = uri.path.orEmpty().split('/').filter { it.isNotEmpty() }
        if (segments.size < 2) return null

        val owner = segments[0]
        val repo = segments[1].removeSuffix(".git")
        if (!isValidSlug(owner) || !isValidSlug(repo)) return null

        val provider = when {
            host == "github.com" || host.endsWith(".github.com") -> GitProvider.GITHUB
            host == "gitlab.com" || host.contains("gitlab") -> GitProvider.GITLAB
            else -> GitProvider.GITEA
        }

        return ParsedGitRepo(
            provider = provider,
            host = host,
            owner = owner,
            repo = repo,
            canonicalUrl = "https://$host/$owner/$repo",
        )
    }

    private fun isValidSlug(value: String): Boolean =
        value.isNotEmpty() && value != "." && value != ".." && SLUG_REGEX.matches(value)
}

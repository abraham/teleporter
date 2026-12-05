package studio.teleporter.companion.domain

import java.net.URI
import studio.teleporter.companion.data.gitreleases.ApkAssetMatcher
import studio.teleporter.companion.data.gitreleases.GitRepoUrlParser
import studio.teleporter.companion.data.gitreleases.ParsedGitRepo
import studio.teleporter.companion.data.scanner.SigningCertExtractor

data class ValidatedFDroidRepoInput(
    val name: String,
    val url: String,
    val fingerprintSha256: String,
)

sealed class FDroidRepoValidationResult {
    data class Valid(val input: ValidatedFDroidRepoInput) : FDroidRepoValidationResult()
    data class Invalid(val errorMessage: String) : FDroidRepoValidationResult()
}

data class ValidatedGitRepoInput(
    val parsed: ParsedGitRepo,
    val displayName: String,
    val assetFilterRegex: String?,
    val includePrereleases: Boolean,
)

sealed class GitRepoValidationResult {
    data class Valid(val input: ValidatedGitRepoInput) : GitRepoValidationResult()
    data class Invalid(
        val repoError: String? = null,
        val regexError: String? = null,
    ) : GitRepoValidationResult() {
        val primaryError: String
            get() = repoError ?: regexError ?: "Invalid repository input."
    }
}

object SourceInputValidator {
    fun validateFDroidRepo(
        name: String,
        url: String,
        fingerprint: String,
    ): FDroidRepoValidationResult {
        val trimmedUrl = url.trim()
        val uri = runCatching { URI(trimmedUrl) }.getOrNull()
        if (uri == null || !uri.scheme.equals("https", ignoreCase = true) || uri.host.isNullOrBlank()) {
            return FDroidRepoValidationResult.Invalid("Enter a valid https:// F-Droid repository URL.")
        }

        val normalizedFp = SigningCertExtractor.normalizeFingerprint(fingerprint)
        val isHexSha256 = normalizedFp.length == 64 &&
            normalizedFp.all { it in '0'..'9' || it in 'A'..'F' }
        if (!isHexSha256) {
            return FDroidRepoValidationResult.Invalid(
                "Enter a valid 64-character SHA-256 signing certificate fingerprint."
            )
        }

        val resolvedName = name.trim().ifEmpty { uri.host ?: "Custom F-Droid Repo" }
        return FDroidRepoValidationResult.Valid(
            ValidatedFDroidRepoInput(
                name = resolvedName,
                url = trimmedUrl,
                fingerprintSha256 = normalizedFp,
            )
        )
    }

    fun validateGitRepo(
        repoInput: String,
        displayName: String = "",
        assetFilterRegex: String? = null,
        includePrereleases: Boolean = false,
    ): GitRepoValidationResult {
        val trimmedRegex = assetFilterRegex?.trim()?.ifEmpty { null }
        val parsed = GitRepoUrlParser.parse(repoInput)
        val regexError = ApkAssetMatcher.validateFilterRegex(trimmedRegex)
        val repoError = when {
            parsed == null -> "Enter owner/repo or a valid https://github.com/owner/repo URL."
            !parsed.isSupportedInV1 -> GitRepoUrlParser.UNSUPPORTED_NON_GITHUB_MESSAGE
            else -> null
        }

        if (repoError != null || regexError != null) {
            return GitRepoValidationResult.Invalid(
                repoError = repoError,
                regexError = regexError,
            )
        }

        val validParsed = parsed!!
        return GitRepoValidationResult.Valid(
            ValidatedGitRepoInput(
                parsed = validParsed,
                displayName = displayName.trim().ifEmpty { validParsed.repo },
                assetFilterRegex = trimmedRegex,
                includePrereleases = includePrereleases,
            )
        )
    }
}

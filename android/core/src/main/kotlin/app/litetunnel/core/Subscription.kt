package app.litetunnel.core

import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URL
import java.time.Instant

data class SubscriptionMeta(
    val title: String? = null,
    val updateIntervalHours: Int? = null,
    val usage: Usage? = null,
    val supportUrl: String? = null,
    val webPageUrl: String? = null,
    val announce: String? = null,
)

data class SkippedEntry(val line: String, val reason: String)

class SubscriptionResult(
    val servers: MutableList<ParsedServer> = ArrayList(),
    val skipped: MutableList<SkippedEntry> = ArrayList(),
    var meta: SubscriptionMeta = SubscriptionMeta(),
    /** `happ://routing/...` lines found in the body; read later by the routing importer. */
    val routingLines: MutableList<String> = ArrayList(),
    /** What came of asking for the provider's own groups; null when the answer itself could have held them. */
    var groupsNote: String? = null,
)

sealed class SubscriptionError(message: String) : Exception(message) {
    data class Http(val code: Int) : SubscriptionError("Сервер подписки ответил $code")
    data object Empty : SubscriptionError("Подписка без серверов: пустой ответ")
    data class NoServers(val what: String) : SubscriptionError("Подписка без серверов: $what")
    data class NothingSupported(val reason: String) : SubscriptionError("В подписке нет поддерживаемых серверов ($reason)")
    data object DeviceLimit : SubscriptionError("Достигнут лимит устройств подписки: отвяжите старое устройство у провайдера")
    data object DeviceIdRefused : SubscriptionError("Провайдер не принял ID устройства и не выдал серверы")
}

object SubscriptionParser {
    /** Splits like Foundation's CharacterSet.newlines. */
    private val newlines = Regex("[\n\u000B\u000C\r\u0085  ]")
    private val linkScheme = Regex("^[A-Za-z][A-Za-z0-9+.-]*://", RegexOption.MULTILINE)

    fun parse(body: ByteArray, headers: Map<String, String>): SubscriptionResult {
        // Device-limit panels answer 200 with a placeholder server and say why
        // in these headers (docs.rw/docs/features/hwid-device-limit).
        fun flag(name: String) = headers.any { it.key.lowercase() == name && it.value.lowercase() == "true" }
        if (flag("x-hwid-max-devices-reached")) throw SubscriptionError.DeviceLimit
        if (flag("x-hwid-not-supported")) throw SubscriptionError.DeviceIdRefused
        val result = parseBody(body)
        result.meta = parseHeaders(headers)
        if (result.servers.isEmpty()) {
            result.skipped.firstOrNull()?.let { throw SubscriptionError.NothingSupported(it.reason) }
            throw noServers(body)
        }
        return result
    }

    /**
     * What came instead of servers, told by its shape: a body can hold a token,
     * so only a short line of plain words is quoted.
     */
    private fun noServers(body: ByteArray): SubscriptionError {
        val text = unwrapped(Base64Text.utf8OrNull(body) ?: return SubscriptionError.NoServers("пришли двоичные данные"))
        if (text.isEmpty()) return SubscriptionError.Empty
        if (text.startsWith("<")) return SubscriptionError.NoServers("пришла веб-страница")
        if (isJson(text)) return SubscriptionError.NoServers("пришли настройки без прокси")
        linkScheme.find(text)?.let { return SubscriptionError.NoServers("пришли ссылки ${it.value}") }
        if (text.length <= 120 && ' ' in text && !newlines.containsMatchIn(text)) {
            return SubscriptionError.NoServers("сервер ответил «$text»")
        }
        return SubscriptionError.NoServers("пришёл текст, ${body.size} байт")
    }

    private fun isJson(text: String) = text.startsWith("{") || text.startsWith("[")

    /**
     * The body without what panels put around it: `#profile-title: ...` lines
     * above JSON, or base64 around all of it.
     */
    private fun unwrapped(body: String): String {
        val text = body.removePrefix("\uFEFF").trim()
        val uncommented = withoutLeadingComments(text)
        if (isJson(uncommented)) return uncommented
        if ("://" !in text) {
            Base64Text.decodeString(text)?.let(::unwrapped)?.takeIf { "://" in it || isJson(it) }?.let { return it }
        }
        return text
    }

    private fun withoutLeadingComments(text: String): String {
        var rest = text
        while (rest.startsWith("#") || rest.startsWith("//")) {
            val end = newlines.find(rest)?.range?.first ?: return ""
            rest = rest.substring(end).trimStart()
        }
        return rest
    }

    fun parseBody(body: ByteArray): SubscriptionResult {
        val result = SubscriptionResult()
        val text = unwrapped(Base64Text.utf8OrNull(body) ?: return result)
        if (text.isEmpty()) return result

        if (isJson(text)) {
            parseJson(text, result)
            return result
        }
        val unknown = ArrayList<SkippedEntry>()
        for (raw in text.split(newlines)) {
            val line = raw.trim()
            if (line.isEmpty() || line.startsWith("#") || line.startsWith("//")) continue
            if (line.lowercase().startsWith("happ://routing/")) {
                result.routingLines.add(line)
                continue
            }
            if (ShareLink.scheme(line) == null) {
                // Some panels put a base64 block per line.
                val decoded = Base64Text.decodeString(line)
                if (decoded != null && "://" in decoded) {
                    val inner = parseBody(decoded.toByteArray())
                    result.servers += inner.servers
                    result.skipped += inner.skipped
                    result.routingLines += inner.routingLines
                } else {
                    serverScheme(line)?.let { unknown.add(SkippedEntry(line, ShareLinkError.UnsupportedScheme(it).message ?: "")) }
                }
                continue
            }
            try {
                result.servers.add(ShareLink.parse(line))
            } catch (e: ShareLinkError) {
                result.skipped.add(SkippedEntry(line, e.message ?: ""))
            }
        }
        // On their own they are no server list: noServers says what came.
        if (result.servers.isNotEmpty() || result.skipped.isNotEmpty()) result.skipped += unknown
        return result
    }

    private val schemeOfLink = Regex("^[A-Za-z][A-Za-z0-9+.-]*(?=://)")
    private val notServers = setOf("http", "https", "happ", "incy", "tg", "mailto", "litetunnel")
    private val notProxies = setOf("direct", "block", "dns", "selector", "urltest")

    /**
     * The scheme of a link to a server of a kind the app does not know, so that
     * it is counted as skipped. Web links, and those of other apps' routing and
     * settings, are not servers.
     */
    internal fun serverScheme(line: String): String? =
        schemeOfLink.find(line)?.value?.lowercase()?.takeIf { it !in notServers }

    /**
     * sing-box JSON: proxy outbounds taken as they are. Xray JSON (an array of
     * configs, one per server, or one config): converted by XrayConfig.
     */
    private fun parseJson(text: String, result: SubscriptionResult) {
        val unknown = SkippedEntry(text.take(80), "Неизвестный формат JSON")
        val json = try {
            Json.parse(text)
        } catch (e: JsonException) {
            result.skipped.add(unknown)
            return
        }
        val configs = json.array ?: listOf(json)
        if (configs.none { it["outbounds"]?.array != null }) result.skipped.add(unknown)
        for (config in configs) {
            val outbounds = config["outbounds"]?.array ?: emptyList()
            if (outbounds.any { it["protocol"] != null }) {
                XrayConfig.parse(config, result)
            } else {
                parseSingBox(outbounds, result)
            }
        }
    }

    private fun parseSingBox(outbounds: List<Json>, result: SubscriptionResult) {
        for (outbound in outbounds) {
            val type = outbound["type"]?.string
            if (type != null && ProxyProtocol.of(type) == null && type !in notProxies) {
                result.skipped.add(SkippedEntry(outbound["tag"]?.string ?: type, ShareLinkError.UnsupportedScheme(type).message ?: ""))
                continue
            }
            val proto = ProxyProtocol.of(type) ?: continue
            val host = outbound["server"]?.string ?: continue
            val port = outbound["server_port"]?.int
                ?: outbound["server_ports"]?.array?.firstOrNull()?.string?.substringBefore(':')?.toIntOrNull()
                ?: continue
            val stripped = outbound.with("tag", null).with("detour", null)
            val name = outbound["tag"]?.string ?: "$host:$port"
            result.servers.add(ParsedServer(name, proto, host, port, stripped, null))
        }
    }

    fun parseHeaders(headers: Map<String, String>): SubscriptionMeta {
        val lower = headers.mapKeys { it.key.lowercase() }
        return SubscriptionMeta(
            title = lower["profile-title"]?.let(::decodeHeaderText),
            updateIntervalHours = lower["profile-update-interval"]?.trim()?.toIntOrNull()?.let { maxOf(1, it) },
            usage = lower["subscription-userinfo"]?.let(::parseUserInfo),
            supportUrl = lower["support-url"]?.let(::urlOrNull),
            webPageUrl = lower["profile-web-page-url"]?.let(::urlOrNull),
            announce = lower["announce"]?.let(::decodeHeaderText)?.ifEmpty { null },
        )
    }

    /** `upload=1; download=2; total=3; expire=1700000000` */
    internal fun parseUserInfo(value: String): Usage? {
        val fields = HashMap<String, Long>()
        for (part in value.split(';')) {
            val kv = part.split('=', limit = 2).filter { it.isNotEmpty() }
            if (kv.size != 2) continue
            val key = kv[0].trim().lowercase()
            val number = kv[1].trim()
            val parsed = number.toLongOrNull() ?: number.toDoubleOrNull()?.takeIf { it.isFinite() }?.toLong()
            if (parsed != null) fields[key] = parsed else fields.remove(key)
        }
        if (fields.isEmpty()) return null
        val expire = fields["expire"]?.takeIf { it > 0 }?.let(Instant::ofEpochSecond)
        return Usage(fields["upload"] ?: 0, fields["download"] ?: 0, fields["total"] ?: 0, expire)
    }

    /** Header text is plain, percent-encoded, or `base64:...`. */
    internal fun decodeHeaderText(value: String): String {
        val trimmed = value.trim()
        if (trimmed.lowercase().startsWith("base64:")) {
            return Base64Text.decodeString(trimmed.substring(7))?.trim() ?: trimmed
        }
        return percentDecode(trimmed) ?: trimmed
    }

    private fun urlOrNull(value: String): String? {
        val s = value.trim()
        if (s.isEmpty()) return null
        return try {
            URI(s)
            s
        } catch (e: Exception) {
            null
        }
    }
}

/**
 * Fetches a subscription. Blocking: call it off the main thread. One request
 * per refresh, a second only after a blank answer, and no cache, so a refresh
 * costs one radio wake-up.
 */
class SubscriptionClient(
    /** x-hwid and the other device headers, sent with every request. */
    private val deviceHeaders: Map<String, String>,
    private val timeoutMs: Int = 15_000,
) {
    fun fetch(subscription: Subscription): SubscriptionResult {
        val result = withJsonFallback(subscription.url) { load(subscription, it) }
        return withProviderGroups(result, subscription.url) { load(subscription, it, GROUPS_TIMEOUT_MS) }
    }

    private fun load(subscription: Subscription, url: String, timeoutMs: Int = this.timeoutMs): SubscriptionResult {
        val connection = try {
            URL(url).openConnection() as HttpURLConnection
        } catch (e: Exception) {
            throw IOException("Неверный адрес подписки", e)
        }
        try {
            connection.connectTimeout = timeoutMs
            connection.readTimeout = timeoutMs
            connection.useCaches = false
            connection.instanceFollowRedirects = true
            connection.setRequestProperty("User-Agent", subscription.userAgent ?: DEFAULT_USER_AGENT)
            connection.setRequestProperty("Accept", "*/*")
            for ((name, value) in deviceHeaders) connection.setRequestProperty(name, value)
            val code = connection.responseCode
            if (code !in 200..299) throw SubscriptionError.Http(code)
            val headers = HashMap<String, String>()
            for ((key, values) in connection.headerFields) {
                if (key != null && values.isNotEmpty()) headers[key] = values.joinToString(", ")
            }
            val body = connection.inputStream.use { it.readBytes() }
            return SubscriptionParser.parse(body, headers)
        } finally {
            connection.disconnect()
        }
    }

    companion object {
        const val DEFAULT_USER_AGENT = "LiteTunnel/0.1"

        /** For an answer worth having only when it comes quickly. */
        private const val GROUPS_TIMEOUT_MS = 6_000

        /**
         * Panels choose the format by the app's name and give one they do not
         * know a list of links, which cannot hold the provider's groups (Xray
         * balancers). The same servers with the groups are at an address any app
         * may ask: `<address>/json` in Remnawave, `<address>/v2ray-json` in
         * Marzban. Its answer is used when it has groups and no fewer servers.
         */
        internal fun withProviderGroups(
            plain: SubscriptionResult,
            url: String,
            load: (String) -> SubscriptionResult,
        ): SubscriptionResult {
            fun isGroup(server: ParsedServer) = ServerGroup.members(server.outbound) != null
            if (plain.servers.none { it.shareLink != null } || plain.servers.any(::isGroup)) return plain
            var refusal = "панель не отдаёт формат Xray JSON"
            for (format in listOf("json", "v2ray-json")) {
                val address = formatUrl(url, format) ?: break
                val json = try {
                    load(address)
                } catch (e: SubscriptionError.Http) {
                    refusal = "панель не отдаёт формат Xray JSON (ответ ${e.code})"
                    continue
                } catch (e: SubscriptionError) {
                    refusal = e.message ?: refusal
                    continue
                } catch (e: Exception) {
                    // No connection or no answer in time: the second would be the same.
                    refusal = "адрес Xray JSON не ответил"
                    break
                }
                val groups = json.servers.filter(::isGroup)
                if (groups.isEmpty()) {
                    refusal = "в формате Xray JSON их нет"
                    continue
                }
                if (json.servers.size - groups.size < plain.servers.size) {
                    // Fewer servers of their own: only the groups are new.
                    return SubscriptionResult(
                        (groups + plain.servers).toMutableList(), plain.skipped, plain.meta, plain.routingLines,
                    )
                }
                return SubscriptionResult(json.servers, json.skipped, plain.meta, plain.routingLines)
            }
            plain.groupsNote = refusal
            return plain
        }

        /**
         * Some Remnawave panels answer blank on the plain address and serve the
         * servers at `<address>/json` (docs.rs/crate/remnawave). A panel without that
         * format answers with an HTTP error: then the blank answer is the news.
         */
        internal fun <T> withJsonFallback(url: String, load: (String) -> T): T =
            try {
                load(url)
            } catch (blank: SubscriptionError.Empty) {
                val json = jsonFormatUrl(url) ?: throw blank
                try {
                    load(json)
                } catch (_: SubscriptionError.Http) {
                    throw blank
                }
            }

        /** Null when the address already asks for JSON or has no path to add it to. */
        internal fun jsonFormatUrl(url: String): String? = formatUrl(url, "json")

        internal fun formatUrl(url: String, format: String): String? {
            val uri = runCatching { URI(url.trim()) }.getOrNull() ?: return null
            val scheme = uri.scheme ?: return null
            val authority = uri.rawAuthority ?: return null
            val path = uri.rawPath.orEmpty().trimEnd('/')
            if (path.isEmpty() || path.endsWith("/json") || path.endsWith("/v2ray-json")) return null
            val query = uri.rawQuery?.let { "?$it" }.orEmpty()
            return "$scheme://$authority$path/$format$query"
        }
    }
}

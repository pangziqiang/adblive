package com.adblive.app.util

import java.net.Inet6Address
import java.net.InetAddress

/** 解析并校验来源白名单（IP 或 CIDR，一行或多空格分隔一条）。 */
object SourceAllowlist {
    fun normalize(text: String): List<String> {
        val out = LinkedHashSet<String>()
        for (raw in text.lineSequence()) {
            val line = raw.substringBefore('#').trim()
            if (line.isEmpty()) continue
            for (token in line.split(Regex("\\s+"))) {
                val entry = token.trim()
                if (entry.isEmpty()) continue
                if (!isValid(entry)) throw IllegalArgumentException(entry)
                out.add(entry)
            }
        }
        return out.toList()
    }

    private fun isDigits(s: String): Boolean = s.isNotEmpty() && s.all { it in '0'..'9' }

    private fun isValid(entry: String): Boolean {
        val slash = entry.indexOf('/')
        val addr = if (slash >= 0) entry.substring(0, slash) else entry
        val prefix = if (slash >= 0) entry.substring(slash + 1) else null
        if (prefix != null && !isDigits(prefix)) return false

        if (addr.contains(':')) {
            if (!addr.matches(Regex("[0-9A-Fa-f:.]+"))) return false
            if (prefix != null && prefix.toInt() !in 0..128) return false
            return try {
                InetAddress.getByName(addr) is Inet6Address
            } catch (_: Exception) {
                false
            }
        }

        val parts = addr.split('.')
        if (parts.size != 4) return false
        for (p in parts) {
            if (!isDigits(p) || p.length > 3 || p.toInt() > 255) return false
        }
        if (prefix != null && prefix.toInt() !in 0..32) return false
        return true
    }
}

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

    /** 判断 ip 是否被 entries（规范化后的 IP/CIDR 列表）中的某一条覆盖。 */
    fun isCovered(entries: List<String>, ip: String): Boolean {
        val target = parse(ip) ?: return false
        for (entry in entries) {
            val rule = parse(entry) ?: continue
            if (rule.first.size != target.first.size) continue
            if (prefixMatches(target.first, rule.first, rule.second)) return true
        }
        return false
    }

    private fun parse(entry: String): Pair<ByteArray, Int>? {
        if (!isValid(entry)) return null
        val slash = entry.indexOf('/')
        val addrStr = if (slash >= 0) entry.substring(0, slash) else entry
        val prefixStr = if (slash >= 0) entry.substring(slash + 1) else null
        val addr = try { InetAddress.getByName(addrStr) } catch (_: Exception) { return null }
        var bytes = addr.address
        val bits = bytes.size * 8
        if (prefixStr != null && prefixStr.toInt() > bits) return null
        if (bytes.size == 16 && isMappedV4(bytes)) {
            bytes = bytes.copyOfRange(12, 16)
            // 映射型 IPv6 按 IPv4 处理时，只有 /96 及更长的前缀能对应到 IPv4 位数
            if (prefixStr != null && prefixStr.toInt() < 96) return null
        }
        val prefix = when {
            prefixStr == null -> bytes.size * 8
            bytes.size == 4 && slash >= 0 && addrStr.contains(':') -> prefixStr.toInt() - 96
            else -> prefixStr.toInt()
        }
        if (prefix !in 0..(bytes.size * 8)) return null
        return bytes to prefix
    }

    private fun isMappedV4(b: ByteArray): Boolean {
        if (b.size != 16) return false
        for (i in 0..9) if (b[i].toInt() != 0) return false
        return b[10].toInt() and 0xFF == 0xFF && b[11].toInt() and 0xFF == 0xFF
    }

    private fun prefixMatches(a: ByteArray, b: ByteArray, prefix: Int): Boolean {
        var bits = prefix
        for (i in a.indices) {
            if (bits <= 0) return true
            val full = if (bits >= 8) 8 else bits
            val mask = (0xFF shl (8 - full)) and 0xFF
            if ((a[i].toInt() and mask) != (b[i].toInt() and mask)) return false
            bits -= 8
        }
        return true
    }
}

package app.morphe.patches.helium

import java.io.File

private val COLOR_ELEMENT =
    Regex("""<color\s+name="([^"]+)"[^>]*>\s*([^<\s]+)\s*</color>""")

private data class ContrastRgb(val r: Int, val g: Int, val b: Int) {
    val maxChannel: Int get() = maxOf(r, g, b)
}

private fun parseContrastHex(raw: String): ContrastRgb? {
    val value = raw.trim()
    if (!value.startsWith("#")) return null
    val body = value.substring(1)
    return when (body.length) {
        3 -> {
            val r = body[0].digitToIntOrNull(16) ?: return null
            val g = body[1].digitToIntOrNull(16) ?: return null
            val b = body[2].digitToIntOrNull(16) ?: return null
            ContrastRgb(r * 17, g * 17, b * 17)
        }
        6 -> {
            val r = body.substring(0, 2).toIntOrNull(16) ?: return null
            val g = body.substring(2, 4).toIntOrNull(16) ?: return null
            val b = body.substring(4, 6).toIntOrNull(16) ?: return null
            ContrastRgb(r, g, b)
        }
        8 -> {
            val a = body.substring(0, 2).toIntOrNull(16) ?: return null
            if (a != 0xFF) return null
            val r = body.substring(2, 4).toIntOrNull(16) ?: return null
            val g = body.substring(4, 6).toIntOrNull(16) ?: return null
            val b = body.substring(6, 8).toIntOrNull(16) ?: return null
            ContrastRgb(r, g, b)
        }
        else -> null
    }
}

private fun formatContrastHex(rgb: ContrastRgb): String =
    "#%02x%02x%02x".format(rgb.r, rgb.g, rgb.b)

private fun parseColorMap(xml: String): Map<String, String> =
    COLOR_ELEMENT.findAll(xml).associate { it.groupValues[1] to it.groupValues[2].trim() }

/**
 * Resolve [name] the way the night configuration does: look in values-night first,
 * then fall back to values, following @color/ alias chains to a literal.
 */
private fun resolveNightLiteral(
    name: String,
    dayColors: Map<String, String>,
    nightColors: Map<String, String>,
): String? {
    var current: String? = name
    val seen = mutableSetOf<String>()
    while (current != null && seen.add(current)) {
        val raw = nightColors[current] ?: dayColors[current] ?: return null
        when {
            raw.startsWith("@color/") -> current = raw.removePrefix("@color/").trim()
            raw.startsWith("#") -> return raw
            else -> return null
        }
    }
    return null
}

/**
 * The upstream AMOLED patch builds values-night-v31/colors.xml from the *day*
 * color values, so a night color that aliases a light text/icon token can be
 * pinned to the dark surface color on API 31+. On Titanium 159 this makes menu
 * item text (for example extension context-menu rows using
 * TextAppearance.DensityAdaptive.ListMenuItem) equal to the #1A1A1A menu
 * background and therefore invisible.
 *
 * For every night-v31 override whose id is itself declared in values-night and
 * whose night alias chain resolves to a non-dark ink/accent color, restore the
 * resolved night color instead of the dark surface override.
 */
internal fun restoreNightTextOverrides(
    nightV31Xml: String,
    dayColors: Map<String, String>,
    nightColors: Map<String, String>,
): Pair<String, Int> {
    var restored = 0
    val out = COLOR_ELEMENT.replace(nightV31Xml) { match ->
        val name = match.groupValues[1]
        val rawOverride = match.groupValues[2].trim()
        if (name !in nightColors) return@replace match.value

        val overrideRgb = parseContrastHex(rawOverride) ?: return@replace match.value
        val resolvedRaw = resolveNightLiteral(name, dayColors, nightColors)
            ?: return@replace match.value
        val resolvedRgb = parseContrastHex(resolvedRaw) ?: return@replace match.value

        // Surface overrides are dark; a night-resolved light/colored value is ink
        // or an icon/accent token and must not be flattened to the surface color.
        if (overrideRgb.maxChannel <= 0x50 && resolvedRgb.maxChannel > 0x50) {
            val target = formatContrastHex(resolvedRgb)
            if (target != rawOverride.lowercase()) {
                restored++
                return@replace """<color name="$name">$target</color>"""
            }
        }
        match.value
    }
    return out to restored
}

private val STYLE_BLOCK =
    Regex("""<style\s+name="([^"]+)"([^>]*)>(.*?)</style>""", RegexOption.DOT_MATCHES_ALL)
private val TEXT_COLOR_ITEM =
    Regex("""(<item\s+name="(?:android:)?textColor"\s*>\s*@color/)([^<\s]+)(\s*</item>)""")
private val STYLE_PARENT_ATTR = Regex("""parent\s*=\s*"([^"]+)"""")
private val STYLE_ITEM = Regex(
    """<item\s+name="([^"]+)"\s*>\s*([^<]*?)\s*</item>""",
    RegexOption.DOT_MATCHES_ALL,
)
private val XML_TAG = Regex("""<[A-Za-z][^>]*>""")
private val TEXT_APPEARANCE_ATTR =
    Regex("""(?:android:|[A-Za-z0-9_]+:)?textAppearance\s*=\s*"@style/([^"]+)"""")
private val STYLE_ATTR = Regex("""\bstyle\s*=\s*"@style/([^"]+)"""")
private val ID_ATTR = Regex("""(?:android:|[A-Za-z0-9_]+:)?id\s*=\s*"@\+?id/([^"]+)"""")

private data class StyleDefinition(
    val file: File,
    val name: String,
    val parentId: String?,
    val body: String,
)

private fun resourceIdOf(value: String): String? =
    Regex("""0x7f[0-9a-fA-F]+""").find(value)?.value?.lowercase()

private fun parseStyles(resourceDirectory: File): Map<String, StyleDefinition> {
    val result = linkedMapOf<String, StyleDefinition>()
    resourceDirectory.listFiles()
        .orEmpty()
        .filter { it.isDirectory && it.name.startsWith("values") }
        .sortedBy { it.name }
        .forEach { dir ->
            val file = dir.resolve("styles.xml")
            if (!file.isFile) return@forEach
            val xml = file.readText()
            STYLE_BLOCK.findAll(xml).forEach { match ->
                val name = match.groupValues[1]
                val id = resourceIdOf(name) ?: return@forEach
                if (id in result) return@forEach
                val parentId = STYLE_PARENT_ATTR
                    .find(match.groupValues[2])
                    ?.groupValues
                    ?.get(1)
                    ?.let(::resourceIdOf)
                result[id] = StyleDefinition(file, name, parentId, match.groupValues[3])
            }
        }
    return result
}

private fun styleTextColorRef(
    styles: Map<String, StyleDefinition>,
    styleId: String,
    depth: Int = 0,
): String? {
    if (depth > 12) return null
    val style = styles[styleId] ?: return null
    var textColorItem: String? = null
    var textAppearanceId: String? = null
    STYLE_ITEM.findAll(style.body).forEach { item ->
        val itemName = item.groupValues[1].removePrefix("android:")
        when (itemName) {
            "textColor" -> if (textColorItem == null) textColorItem = item.groupValues[2]
            "textAppearance" -> if (textAppearanceId == null) {
                textAppearanceId = resourceIdOf(item.groupValues[2])
            }
        }
    }
    textColorItem?.let { raw ->
        Regex("""@color/([^"\s]+)""").find(raw)?.groupValues?.get(1)?.let { ref ->
            return ref
        }
    }
    textAppearanceId?.let { id ->
        styleTextColorRef(styles, id, depth + 1)?.let { return it }
    }
    style.parentId?.let { parent ->
        styleTextColorRef(styles, parent, depth + 1)?.let { return it }
    }
    return null
}

private fun styleRefFromTag(tag: String): String? =
    TEXT_APPEARANCE_ATTR.find(tag)?.groupValues?.get(1)
        ?: STYLE_ATTR.find(tag)?.groupValues?.get(1)

private fun findTagWithId(xml: String, idName: String): String? {
    val idPattern = Regex("""@\+?id/${Regex.escape(idName)}"""")
    return XML_TAG.findAll(xml).map { it.value }.firstOrNull { idPattern.containsMatchIn(it) }
}

/**
 * Extension context-menu rows use Chromium's plain `list_menu_item` layout
 * (style `TextAppearance.DensityAdaptive.ListMenuItem` -> static
 * `list_menu_item_text_color_list`). Regular context-menu rows override that
 * style with the Material You-aware `default_text_color_list` selector
 * (`?attr/...`). Point the extension list item text style at the same selector
 * as regular context-menu rows so it follows the Material You text color too.
 */
internal fun alignExtensionMenuTextWithMaterialYou(resourceDirectory: File): Pair<String, Int> {
    val layoutDirs = resourceDirectory.listFiles()
        .orEmpty()
        .filter { it.isDirectory && it.name.startsWith("layout") }
    val layouts = layoutDirs
        .flatMap { it.listFiles().orEmpty().toList() }
        .filter { it.isFile && it.extension.equals("xml", ignoreCase = true) }

    var extensionStyleId: String? = null
    val menuRowStyleIds = mutableSetOf<String>()
    layouts.forEach { file ->
        val xml = file.readText()
        if (xml.contains("@id/menu_item_subtitle")) {
            val tag = findTagWithId(xml, "menu_item_text")
            val styleRef = tag?.let(::styleRefFromTag)
            if (extensionStyleId == null && styleRef != null) {
                extensionStyleId = resourceIdOf(styleRef)
            }
        }
        if (xml.contains("@id/menu_row_text")) {
            val tag = findTagWithId(xml, "menu_row_text")
            val styleRef = tag?.let(::styleRefFromTag)
            styleRef?.let(::resourceIdOf)?.let { menuRowStyleIds += it }
        }
    }
    val extId = extensionStyleId ?: return "" to 0
    val styles = parseStyles(resourceDirectory)
    val extensionColorRef = styleTextColorRef(styles, extId) ?: return "" to 0
    val materialYouColorRef = menuRowStyleIds
        .asSequence()
        .filter { it != extId }
        .mapNotNull { styleTextColorRef(styles, it) }
        .firstOrNull { it != extensionColorRef }
        ?: return "" to 0

    val style = styles[extId] ?: return "" to 0
    val original = style.file.readText()
    var changed = 0
    val updated = STYLE_BLOCK.replace(original) outer@{ match ->
        if (resourceIdOf(match.groupValues[1]) != extId) return@outer match.value
        TEXT_COLOR_ITEM.replace(match.value) inner@{ item ->
            val current = item.groupValues[2]
            if (current == materialYouColorRef) return@inner item.value
            changed++
            item.groupValues[1] + materialYouColorRef + item.groupValues[3]
        }
    }
    if (changed > 0) {
        style.file.writeText(updated)
    }
    return materialYouColorRef to changed
}

internal data class AmoledTextFixResult(
    val restoredNightV31: Int,
    val materialYouAligned: Int,
    val materialYouColorRef: String,
)

internal fun applyTitaniumAmoledTextFixes(resourceDirectory: File): AmoledTextFixResult {
    val dayFile = resourceDirectory.resolve("values/colors.xml")
    val nightFile = resourceDirectory.resolve("values-night/colors.xml")
    val nightV31File = resourceDirectory.resolve("values-night-v31/colors.xml")
    var restored = 0
    if (nightV31File.isFile && dayFile.isFile && nightFile.isFile) {
        val dayColors = parseColorMap(dayFile.readText())
        val nightColors = parseColorMap(nightFile.readText())
        val nightV31Xml = nightV31File.readText()
        val (fixedXml, count) = restoreNightTextOverrides(nightV31Xml, dayColors, nightColors)
        restored = count
        if (restored > 0) {
            nightV31File.writeText(fixedXml)
        }
    }
    val (materialYouColorRef, aligned) =
        alignExtensionMenuTextWithMaterialYou(resourceDirectory)
    return AmoledTextFixResult(restored, aligned, materialYouColorRef)
}

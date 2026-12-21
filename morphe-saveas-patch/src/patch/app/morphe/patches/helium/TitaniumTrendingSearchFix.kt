package app.morphe.patches.helium

import app.morphe.patcher.extensions.InstructionExtensions.addInstructions
import app.morphe.patcher.patch.BytecodePatchContext
import com.android.tools.smali.dexlib2.Opcode
import com.android.tools.smali.dexlib2.iface.ClassDef
import com.android.tools.smali.dexlib2.iface.Method
import com.android.tools.smali.dexlib2.iface.instruction.OneRegisterInstruction
import com.android.tools.smali.dexlib2.iface.instruction.ReferenceInstruction
import com.android.tools.smali.dexlib2.iface.instruction.TwoRegisterInstruction
import com.android.tools.smali.dexlib2.iface.reference.FieldReference
import com.android.tools.smali.dexlib2.iface.reference.MethodReference

private const val TRENDING_FILTER_HELPER = "Lapp/morphe/extension/helium/TrendingSearchFilter;"
private const val AUTOCOMPLETE_RESULT_TYPE =
    "Lorg/chromium/components/omnibox/AutocompleteResult;"
private const val AUTOCOMPLETE_MATCH_TYPE =
    "Lorg/chromium/components/omnibox/AutocompleteMatch;"

private data class TrendingFilterSite(
    val classDef: ClassDef,
    val method: Method,
    val listFieldIndex: Int,
    val listRegister: Int,
    val sizeRegister: Int,
)

private fun findTrendingFilterSites(classes: List<ClassDef>): List<TrendingFilterSite> {
    val sites = mutableListOf<TrendingFilterSite>()
    for (classDef in classes) {
        for (method in classDef.methods) {
            if (method.returnType != "Z" || method.parameterTypes.isNotEmpty()) continue
            val instructions = method.implementation?.instructions?.toList() ?: continue
            var siteIndex = -1
            var listRegister = -1
            var sizeRegister = -1
            for (index in 0 until instructions.size) {
                val insn = instructions[index] as? ReferenceInstruction ?: continue
                val fieldRef = insn.reference as? FieldReference ?: continue
                if (insn.opcode != Opcode.IGET_OBJECT) continue
                if (fieldRef.definingClass != AUTOCOMPLETE_RESULT_TYPE) continue
                if (fieldRef.type != "Ljava/util/List;") continue

                if (index + 2 >= instructions.size) continue
                val sizeCall = instructions[index + 1] as? ReferenceInstruction ?: continue
                if (sizeCall.opcode != Opcode.INVOKE_INTERFACE) continue
                val sizeRef = sizeCall.reference as? MethodReference ?: continue
                if (sizeRef.definingClass != "Ljava/util/List;" ||
                    sizeRef.name != "size" ||
                    sizeRef.returnType != "I" ||
                    sizeRef.parameterTypes.isNotEmpty()
                ) {
                    continue
                }
                val moveResult = instructions[index + 2]
                if (moveResult.opcode != Opcode.MOVE_RESULT) continue
                siteIndex = index
                listRegister = (insn as? TwoRegisterInstruction)?.registerA ?: continue
                sizeRegister = (moveResult as? OneRegisterInstruction)?.registerA ?: continue
                break
            }
            if (siteIndex < 0) continue

            val usesMatchField = instructions.any { insn ->
                val ref = insn as? ReferenceInstruction ?: return@any false
                val field = ref.reference as? FieldReference ?: return@any false
                field.definingClass == AUTOCOMPLETE_MATCH_TYPE
            }
            if (!usesMatchField) continue
            sites += TrendingFilterSite(
                classDef = classDef,
                method = method,
                listFieldIndex = siteIndex,
                listRegister = listRegister,
                sizeRegister = sizeRegister,
            )
        }
    }
    return sites
}

internal fun applyTitaniumTrendingSearchDisable(context: BytecodePatchContext) {
    val classes = mutableListOf<ClassDef>()
    context.classDefForEach { classes += it }
    val sites = findTrendingFilterSites(classes)
    if (sites.size != 1) {
        error(
            "Titanium trending search disable: expected one omnibox suggestion builder site, " +
                "found ${sites.size}",
        )
    }
    val site = sites.single()
    val mutableClass = context.mutableClassDefBy(site.classDef)
    val mutableMethod = mutableClass.methods.single { candidate ->
        candidate.name == site.method.name &&
            candidate.returnType == site.method.returnType &&
            candidate.parameterTypes.map { it.toString() } ==
                site.method.parameterTypes.map { it.toString() }
    }
    val listReg = site.listRegister
    val sizeReg = site.sizeRegister
    mutableMethod.addInstructions(
        site.listFieldIndex + 3,
        """
            invoke-static {v$listReg}, $TRENDING_FILTER_HELPER->filterTrending(Ljava/util/List;)Ljava/util/List;
            move-result-object v$listReg
            invoke-interface {v$listReg}, Ljava/util/List;->size()I
            move-result v$sizeReg
        """.trimIndent(),
    )
}

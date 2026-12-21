package app.morphe.patches.helium

import app.morphe.patcher.extensions.InstructionExtensions.addInstructions
import app.morphe.patcher.extensions.InstructionExtensions.replaceInstruction
import app.morphe.patcher.patch.BytecodePatchContext
import com.android.tools.smali.dexlib2.Opcode
import com.android.tools.smali.dexlib2.iface.ClassDef
import com.android.tools.smali.dexlib2.iface.Method
import com.android.tools.smali.dexlib2.iface.instruction.FiveRegisterInstruction
import com.android.tools.smali.dexlib2.iface.instruction.OneRegisterInstruction
import com.android.tools.smali.dexlib2.iface.instruction.ReferenceInstruction
import com.android.tools.smali.dexlib2.iface.instruction.TwoRegisterInstruction
import com.android.tools.smali.dexlib2.iface.reference.FieldReference
import com.android.tools.smali.dexlib2.iface.reference.MethodReference
import com.android.tools.smali.dexlib2.iface.reference.StringReference

internal const val SAVE_AS_PACKAGE = "io.github.jqssun.helium"
internal const val SAVE_AS_HELPER = "Lapp/morphe/extension/helium/SaveAsFix;"
private const val BRIDGE_TYPE = "Lorg/chromium/chrome/browser/download/DownloadDialogBridge;"
private const val CUSTOM_VIEW_TYPE = "Lorg/chromium/chrome/browser/download/dialogs/DownloadLocationCustomView;"
private const val PROFILE_TYPE = "Lorg/chromium/chrome/browser/profiles/Profile;"
private const val PREF_SERVICE_TYPE = "Lorg/chromium/components/prefs/PrefService;"
private const val PROPERTY_MODEL_TYPE = "Lorg/chromium/ui/modelutil/PropertyModel;"
private const val SMART_SUGGESTION_STRING = "SmartSuggestionForLargeDownloads"
private const val PROMPT_KEY_STRING = "download.prompt_for_download"



private fun ClassDef.methodNames(): Set<String> = methods.mapTo(mutableSetOf()) { it.name }

private fun methodParamTypes(method: Method): List<String> =
    method.parameterTypes.map { it.toString() }

private fun methodInHierarchy(
    classByType: Map<String, ClassDef>,
    start: String,
): List<Method> {
    val result = mutableListOf<Method>()
    var type: String? = start
    val seen = mutableSetOf<String>()
    while (type != null && seen.add(type)) {
        val classDef = classByType[type] ?: break
        result += classDef.methods
        type = classDef.superclass
    }
    return result
}

private fun modalShowMethodOf(
    classByType: Map<String, ClassDef>,
    type: String,
): Method? {
    return methodInHierarchy(classByType, type).firstOrNull { method ->
        method.returnType == "V" &&
            methodParamTypes(method) == listOf("I", PROPERTY_MODEL_TYPE, "Z")
    }
}

private fun isModalShowReference(ref: MethodReference): Boolean =
    ref.returnType == "V" &&
        ref.parameterTypes.map { it.toString() } == listOf("I", PROPERTY_MODEL_TYPE, "Z")

private data class ShowCallSite(
    val classDef: ClassDef,
    val method: Method,
    val igetIndex: Int,
    val invokeIndex: Int,
    val registers: List<Int>,
)

private data class PromptContextSite(
    val classDef: ClassDef,
    val method: Method,
    val keyStringIndex: Int,
    val prefServiceRegister: Int,
    val managedIpBooleanIndex: Int,
    val managedValueRegister: Int,
)

private fun findCoordinator(classes: List<ClassDef>, classByType: Map<String, ClassDef>): ClassDef {
    val candidates = classes.filter { classDef ->
        val fieldTypes = classDef.fields.map { it.type }.toSet()
        if (BRIDGE_TYPE !in fieldTypes || PROFILE_TYPE !in fieldTypes ||
            CUSTOM_VIEW_TYPE !in fieldTypes || PROPERTY_MODEL_TYPE !in fieldTypes ||
            "I" !in fieldTypes || "Ljava/lang/String;" !in fieldTypes
        ) {
            return@filter false
        }
        fieldTypes.any { modalShowMethodOf(classByType, it) != null }
    }
    if (candidates.size != 1) {
        error("Titanium Save As fix: expected one coordinator class, found ${candidates.size}")
    }
    return candidates.single()
}

private fun findShowCallSites(
    classes: List<ClassDef>,
    coordinator: ClassDef,
    modalManagerType: String,
): List<ShowCallSite> {
    val sites = mutableListOf<ShowCallSite>()
    for (classDef in classes) {
        if (classDef.fields.none { it.type == coordinator.type }) continue
        for (method in classDef.methods) {
            val instructions = method.implementation?.instructions?.toList() ?: continue
            for (i in 1 until instructions.size) {
                val invoke = instructions[i] as? ReferenceInstruction ?: continue
                if (invoke.opcode != Opcode.INVOKE_VIRTUAL) continue
                val ref = invoke.reference as? MethodReference ?: continue
                if (ref.definingClass != modalManagerType || !isModalShowReference(ref)) continue
                val invokeRegs = invoke as? FiveRegisterInstruction ?: continue
                if (invokeRegs.registerCount != 4) continue
                val regs = listOf(
                    invokeRegs.registerC,
                    invokeRegs.registerD,
                    invokeRegs.registerE,
                    invokeRegs.registerF,
                )
                val prev = instructions[i - 1] as? ReferenceInstruction ?: continue
                if (prev.opcode != Opcode.IGET_OBJECT) continue
                val fieldRef = prev.reference as? FieldReference ?: continue
                if (fieldRef.definingClass != coordinator.type || fieldRef.type != modalManagerType) {
                    continue
                }
                val prevRegs = prev as? TwoRegisterInstruction ?: continue
                if (prevRegs.registerA != regs[0] || prevRegs.registerB != regs[0]) continue
                sites += ShowCallSite(classDef, method, i - 1, i, regs)
            }
        }
    }
    return sites
}

private fun findPromptContextSite(classes: List<ClassDef>): PromptContextSite {
    val sites = mutableListOf<PromptContextSite>()
    for (classDef in classes) {
        for (method in classDef.methods) {
            val instructions = method.implementation?.instructions?.toList() ?: continue
            var hasSmartSuggestion = false
            var keyIndex = -1
            for ((index, insn) in instructions.withIndex()) {
                val refInsn = insn as? ReferenceInstruction ?: continue
                if (refInsn.opcode != Opcode.CONST_STRING) continue
                val value = (refInsn.reference as? StringReference)?.string ?: continue
                if (value == SMART_SUGGESTION_STRING) hasSmartSuggestion = true
                if (value == PROMPT_KEY_STRING) keyIndex = index
            }
            if (!hasSmartSuggestion || keyIndex < 0) continue
            if (keyIndex + 1 >= instructions.size) continue
            val prefCall = instructions[keyIndex + 1] as? ReferenceInstruction ?: continue
            if (prefCall.opcode != Opcode.INVOKE_VIRTUAL) continue
            val prefRef = prefCall.reference as? MethodReference ?: continue
            if (prefRef.definingClass != PREF_SERVICE_TYPE) continue
            if (prefRef.parameterTypes.map { it.toString() } != listOf("Ljava/lang/String;")) continue
            if (prefRef.returnType != "Z") continue
            val prefRegs = prefCall as? FiveRegisterInstruction ?: continue
            if (prefRegs.registerCount != 2) continue
            val prefServiceRegister = prefRegs.registerC

            var iputIndex = -1
            var managedReg = -1
            for (j in keyIndex + 2 until minOf(instructions.size, keyIndex + 8)) {
                val insn = instructions[j]
                if (insn.opcode == Opcode.IPUT_BOOLEAN) {
                    val iputRegs = insn as? TwoRegisterInstruction ?: continue
                    iputIndex = j
                    managedReg = iputRegs.registerA
                    break
                }
            }
            if (iputIndex < 0) continue
            sites += PromptContextSite(
                classDef = classDef,
                method = method,
                keyStringIndex = keyIndex,
                prefServiceRegister = prefServiceRegister,
                managedIpBooleanIndex = iputIndex,
                managedValueRegister = managedReg,
            )
        }
    }
    if (sites.size != 1) {
        error("Titanium Save As fix: expected one prompt-context method, found ${sites.size}")
    }
    return sites.single()
}

private fun mutableMethodOf(
    context: app.morphe.patcher.patch.BytecodePatchContext,
    classDef: ClassDef,
    method: Method,
) = context.mutableClassDefBy(classDef).methods.single { candidate ->
    candidate.name == method.name &&
        candidate.returnType == method.returnType &&
        methodParamTypes(candidate as Method) == methodParamTypes(method)
}

/**
 * Restores expected behavior of the download dialog's "Don't show again" checkbox for
 * Save As downloads.
 *
 * Titanium enables kEnableDownloadSaveAsContextMenu, so Chromium forces the download
 * location dialog (FORCE_PROMPT / NAME_CONFLICT / LOCATION_SUGGESTION) even after the
 * user saved HIDE (DONT_SHOW). The patch injects calls into an extension helper that
 * reads the coordinator's dialog type/profile/managed flag and PrefService, suppresses
 * the dialog when the saved preference is DONT_SHOW, and confirms the download with the
 * suggested path via the existing onDismiss handler.
 */
internal fun applyTitaniumSaveAsFix(context: BytecodePatchContext) {
        val classes = mutableListOf<ClassDef>()
        context.classDefForEach { classes += it }
        val classByType = classes.associateBy { it.type }

        val coordinator = findCoordinator(classes, classByType)
        val modalManagerType = coordinator.fields.map { it.type }.first {
            modalShowMethodOf(classByType, it) != null
        }
        val showSites = findShowCallSites(classes, coordinator, modalManagerType)
        if (showSites.size != 1) {
            error("Titanium Save As fix: expected one Save As dialog show call, found ${showSites.size}")
        }
        val showSite = showSites.single()

        val promptSite = findPromptContextSite(classes)

        // 1) Capture PrefService and the policy-managed flag before the coordinator posts its dialog lambda.
        val promptMethod = mutableMethodOf(context, promptSite.classDef, promptSite.method)
        val managedCall = "invoke-static {v${promptSite.managedValueRegister}}, " +
            "$SAVE_AS_HELPER->setManaged(Z)V"
        val prefCall = "invoke-static {v${promptSite.prefServiceRegister}}, " +
            "$SAVE_AS_HELPER->recordPrefService(Ljava/lang/Object;)V"
        promptMethod.addInstructions(promptSite.managedIpBooleanIndex + 1, managedCall)
        promptMethod.addInstructions(promptSite.keyStringIndex, prefCall)

        // 2) Replace ModalDialogManager.showDialog(...) call with helper dispatch. The coordinator
        //    object is kept in the invoke's first register by turning the preceding iget-object
        //    into nop (the getter loaded the modal manager into that same register).
        val showMethod = mutableMethodOf(context, showSite.classDef, showSite.method)
        val delegate = "invoke-static {v${showSite.registers[0]}, v${showSite.registers[1]}, " +
            "v${showSite.registers[2]}, v${showSite.registers[3]}}, " +
            "$SAVE_AS_HELPER->onShowDialog(Ljava/lang/Object;ILjava/lang/Object;Z)V"
        showMethod.replaceInstruction(showSite.invokeIndex, delegate)
        showMethod.replaceInstruction(showSite.igetIndex, "nop")
}

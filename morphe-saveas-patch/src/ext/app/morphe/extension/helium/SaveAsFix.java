package app.morphe.extension.helium;

import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.Spinner;

import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.util.ArrayList;
import java.util.List;

/**
 * Runtime helper injected into Titanium Browser by the Morphe patch
 * "Titanium Save As fix".
 *
 * Makes the download dialog's "Don't show again" preference apply to
 * Save As downloads too (FORCE_PROMPT / NAME_CONFLICT / LOCATION_SUGGESTION),
 * which Chromium otherwise forces to prompt even when the saved preference
 * is DONT_SHOW. Obfuscated class/member names are discovered dynamically.
 */
public final class SaveAsFix {
    private static final String TAG = "TitaniumSaveAsFix";
    private static final String KEY_PROMPT_ANDROID = "download.prompt_for_download_android";
    private static final int DIALOG_NAME_CONFLICT = 4;
    private static final int DIALOG_LOCATION_SUGGESTION = 6;
    private static final int DIALOG_FORCE_PROMPT = 7;
    private static final int PROMPT_DONT_SHOW = 2;
    private static final int DISMISS_POSITIVE = 1;
    private static final int MAX_CONFIRM_ATTEMPTS = 100;

    private static volatile Object sPrefService;
    private static volatile Method sPrefGetIntMethod;
    private static volatile boolean sManaged;

    private static volatile Object sModalManager;
    private static volatile Method sModalShowMethod;
    private static volatile Field sDialogTypeField;
    private static volatile Field sProfileField;
    private static volatile Field sCustomViewField;
    private static volatile Field sCheckBoxField;
    private static volatile Field sSpinnerField;
    private static volatile Field sFileNameField;
    private static volatile List<Field> sModelFields = new ArrayList<Field>();
    private static volatile List<Method> sDismissCandidates = new ArrayList<Method>();
    private static volatile boolean sCoordinatorResolved;

    private static volatile Pending sPending;

    private static final class Pending {
        final Object coordinator;
        final Object model;
        int attempts;

        Pending(Object coordinator, Object model) {
            this.coordinator = coordinator;
            this.model = model;
        }
    }

    private SaveAsFix() {}

    /** Called by injected bytecode right after the profile PrefService is fetched. */
    public static void recordPrefService(Object prefService) {
        if (prefService == null) return;
        sPrefService = prefService;
        if (sPrefGetIntMethod == null) {
            try {
                Method found = null;
                for (Method m : prefService.getClass().getDeclaredMethods()) {
                    if (Modifier.isStatic(m.getModifiers())) continue;
                    Class<?>[] p = m.getParameterTypes();
                    if (p.length == 1 && p[0] == String.class && m.getReturnType() == int.class) {
                        m.setAccessible(true);
                        found = m;
                        break;
                    }
                }
                sPrefGetIntMethod = found;
            } catch (Throwable t) {
                Log.w(TAG, "PrefService getInteger lookup failed", t);
            }
        }
    }

    /** Called by injected bytecode with DownloadDialogBridge.isLocationDialogManaged(profile). */
    public static void setManaged(boolean managed) {
        sManaged = managed;
    }

    /**
     * Replaces the coordinator's ModalDialogManager.showDialog(int, PropertyModel, boolean)
     * invocation. Shows the dialog normally, or suppresses it and auto-confirms when the
     * saved preference is DONT_SHOW.
     */
    public static void onShowDialog(Object coordinator, int modalType, Object model, boolean flag) {
        try {
            if (coordinator == null) return;
            resolveCoordinator(coordinator);
            if (!sCoordinatorResolved || sDialogTypeField == null || sProfileField == null
                    || sCustomViewField == null) {
                showOriginal(coordinator, modalType, model, flag);
                return;
            }
            Object customView = sCustomViewField.get(coordinator);
            if (customView == null) {
                showOriginal(coordinator, modalType, model, flag);
                return;
            }

            int dialogType = sDialogTypeField.getInt(coordinator);
            if (dialogType != DIALOG_FORCE_PROMPT
                    && dialogType != DIALOG_NAME_CONFLICT
                    && dialogType != DIALOG_LOCATION_SUGGESTION) {
                showOriginal(coordinator, modalType, model, flag);
                return;
            }

            Object profile = sProfileField.get(coordinator);
            if (profile == null || isOffTheRecord(profile) || sManaged) {
                showOriginal(coordinator, modalType, model, flag);
                return;
            }

            Object prefService = sPrefService;
            Method getInt = sPrefGetIntMethod;
            if (prefService == null || getInt == null) {
                Log.w(TAG, "PrefService not captured, leaving dialog unchanged");
                showOriginal(coordinator, modalType, model, flag);
                return;
            }
            int promptStatus = ((Integer) getInt.invoke(prefService, KEY_PROMPT_ANDROID)).intValue();
            if (promptStatus != PROMPT_DONT_SHOW) {
                showOriginal(coordinator, modalType, model, flag);
                return;
            }

            sPending = new Pending(coordinator, model);
            Log.i(TAG, "Skipping Save As dialog (type=" + dialogType + ")");
            scheduleConfirm(0);
        } catch (Throwable t) {
            Log.e(TAG, "onShowDialog failed", t);
            try {
                showOriginal(coordinator, modalType, model, flag);
            } catch (Throwable ignored) {
            }
        }
    }

    private static void scheduleConfirm(final int attempt) {
        if (attempt > MAX_CONFIRM_ATTEMPTS) {
            Log.w(TAG, "Timed out waiting for directory spinner");
            sPending = null;
            return;
        }
        Handler handler = new Handler(Looper.getMainLooper());
        handler.postDelayed(new Runnable() {
            @Override
            public void run() {
                if (sPending == null) return;
                if (maybeConfirmPending()) return;
                scheduleConfirm(attempt + 1);
            }
        }, attempt == 0 ? 0L : 50L);
    }

    private static boolean maybeConfirmPending() {
        Pending p = sPending;
        if (p == null) return true;
        try {
            Object coord = p.coordinator;
            Object view = sCustomViewField.get(coord);
            if (view == null) {
                sPending = null;
                return true;
            }
            Object spinnerObj = sSpinnerField == null ? null : sSpinnerField.get(view);
            if (!(spinnerObj instanceof Spinner)) return false;
            Spinner spinner = (Spinner) spinnerObj;
            if (spinner.getSelectedItem() == null) return false;

            if (sFileNameField != null) {
                Object nameObj = sFileNameField.get(view);
                if (nameObj instanceof EditText) {
                    EditText name = (EditText) nameObj;
                    if (name.getText() == null || name.getText().length() == 0) return false;
                }
            }

            Object checkBoxObj = sCheckBoxField == null ? null : sCheckBoxField.get(view);
            if (checkBoxObj instanceof CheckBox) {
                CheckBox checkBox = (CheckBox) checkBoxObj;
                if (!checkBox.isChecked()) checkBox.setChecked(true);
            }

            sPending = null;
            for (Method m : sDismissCandidates) {
                try {
                    m.invoke(coord, p.model, Integer.valueOf(DISMISS_POSITIVE));
                } catch (Throwable t) {
                    Log.w(TAG, "dismiss candidate failed: " + m, t);
                }
                if (sCustomViewField.get(coord) == null) {
                    Log.i(TAG, "Save As completed without showing dialog");
                    return true;
                }
            }
            Log.w(TAG, "Coordinator did not accept positive confirmation");
            return true;
        } catch (Throwable t) {
            Log.e(TAG, "confirm failed", t);
            sPending = null;
            return true;
        }
    }

    private static void showOriginal(Object coordinator, int modalType, Object model, boolean flag) {
        try {
            Object modalManager = sModalManager;
            if (modalManager == null) {
                resolveCoordinator(coordinator);
                modalManager = sModalManager;
            }
            if (modalManager == null || sModalShowMethod == null) {
                Log.w(TAG, "Modal manager not resolved; cannot show dialog");
                return;
            }
            sModalShowMethod.invoke(modalManager, Integer.valueOf(modalType), model, Boolean.valueOf(flag));
        } catch (Throwable t) {
            Log.e(TAG, "showOriginal failed", t);
        }
    }

    private static synchronized void resolveCoordinator(Object coordinator) {
        if (sCoordinatorResolved) return;
        try {
            Class<?> coordClass = coordinator.getClass();
            List<Field> ints = new ArrayList<Field>();
            List<Field> profiles = new ArrayList<Field>();
            List<Field> views = new ArrayList<Field>();
            List<Field> models = new ArrayList<Field>();
            Field modalField = null;
            Method modalMethod = null;

            for (Field f : coordClass.getDeclaredFields()) {
                if (Modifier.isStatic(f.getModifiers())) continue;
                f.setAccessible(true);
                Class<?> t = f.getType();
                if (t == int.class) {
                    ints.add(f);
                } else if ("org.chromium.chrome.browser.profiles.Profile".equals(t.getName())) {
                    profiles.add(f);
                } else if ("org.chromium.chrome.browser.download.dialogs.DownloadLocationCustomView"
                        .equals(t.getName())) {
                    views.add(f);
                } else if ("org.chromium.ui.modelutil.PropertyModel".equals(t.getName())) {
                    models.add(f);
                }
                if (!t.isPrimitive() && modalMethod == null) {
                    Method candidate = findModalShowMethod(t);
                    if (candidate != null) {
                        modalField = f;
                        modalMethod = candidate;
                    }
                }
            }
            if (ints.size() != 1 || profiles.size() != 1 || views.size() != 1
                    || modalField == null || modalMethod == null) {
                Log.w(TAG, "Coordinator layout not recognized: int=" + ints.size()
                        + " profile=" + profiles.size() + " view=" + views.size()
                        + " modal=" + modalMethod);
                return;
            }
            sDialogTypeField = ints.get(0);
            sProfileField = profiles.get(0);
            sCustomViewField = views.get(0);
            sModelFields = models;
            sModalManager = modalField.get(coordinator);
            modalMethod.setAccessible(true);
            sModalShowMethod = modalMethod;

            Class<?> viewClass = views.get(0).getType();
            for (Field f : viewClass.getDeclaredFields()) {
                if (Modifier.isStatic(f.getModifiers())) continue;
                f.setAccessible(true);
                Class<?> t = f.getType();
                if (CheckBox.class.isAssignableFrom(t)) {
                    sCheckBoxField = f;
                } else if (Spinner.class.isAssignableFrom(t)) {
                    sSpinnerField = f;
                } else if (EditText.class.isAssignableFrom(t)) {
                    sFileNameField = f;
                }
            }
            for (Method m : coordClass.getDeclaredMethods()) {
                if (Modifier.isStatic(m.getModifiers())) continue;
                Class<?>[] p = m.getParameterTypes();
                if (p.length == 2
                        && "org.chromium.ui.modelutil.PropertyModel".equals(p[0].getName())
                        && p[1] == int.class && m.getReturnType() == void.class) {
                    m.setAccessible(true);
                    sDismissCandidates.add(m);
                }
            }
            sCoordinatorResolved = true;
            Log.i(TAG, "Coordinator hooks resolved: modal=" + modalField
                    + " dismiss=" + sDismissCandidates.size()
                    + " checkbox=" + sCheckBoxField + " spinner=" + sSpinnerField);
        } catch (Throwable t) {
            Log.e(TAG, "resolveCoordinator failed", t);
        }
    }

    private static Method findModalShowMethod(Class<?> cls) {
        try {
            for (Class<?> c = cls; c != null && c != Object.class; c = c.getSuperclass()) {
                for (Method m : c.getDeclaredMethods()) {
                    if (m.getReturnType() != void.class) continue;
                    Class<?>[] p = m.getParameterTypes();
                    if (p.length == 3 && p[0] == int.class
                            && "org.chromium.ui.modelutil.PropertyModel".equals(p[1].getName())
                            && p[2] == boolean.class) {
                        return m;
                    }
                }
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    private static boolean isOffTheRecord(Object profile) {
        try {
            for (Field f : profile.getClass().getDeclaredFields()) {
                if (Modifier.isStatic(f.getModifiers())) continue;
                if (f.getType().getName().endsWith("OtrProfileId")) {
                    f.setAccessible(true);
                    return f.get(profile) != null;
                }
            }
        } catch (Throwable ignored) {
        }
        return false;
    }
}

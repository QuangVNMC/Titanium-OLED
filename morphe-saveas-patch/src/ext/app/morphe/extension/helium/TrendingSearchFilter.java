package app.morphe.extension.helium;

import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.List;

/**
 * Filters Chromium omnibox "Related to recent search activity" and
 * "Trending Searches" suggestion groups out of the New Tab Page zero-prefix
 * suggestion list.
 *
 * The proto group IDs are GROUP_PREVIOUS_SEARCH_RELATED = 10000,
 * GROUP_PREVIOUS_SEARCH_RELATED_ENTITY_CHIPS = 10001,
 * GROUP_TRENDS = 10002 and GROUP_TRENDS_ENTITY_CHIPS = 10003
 * (third_party/omnibox_proto/groups.proto).
 * Obfuscated release builds may remove the getGroupId() accessor, so fall back
 * to parsing mGroupId from AutocompleteMatch.toString().
 */
public final class TrendingSearchFilter {
    private static final int GROUP_PREVIOUS_SEARCH_RELATED = 10000;
    private static final int GROUP_PREVIOUS_SEARCH_RELATED_ENTITY_CHIPS = 10001;
    private static final int GROUP_TRENDS = 10002;
    private static final int GROUP_TRENDS_ENTITY_CHIPS = 10003;

    private TrendingSearchFilter() {}

    public static List filterTrending(List matches) {
        if (matches == null || matches.isEmpty()) return matches;
        ArrayList<Object> filtered = new ArrayList<Object>(matches.size());
        boolean changed = false;
        for (Object match : matches) {
            if (match != null && isTrendingMatch(match)) {
                changed = true;
                continue;
            }
            filtered.add(match);
        }
        return changed ? filtered : matches;
    }

    private static boolean isTrendingMatch(Object match) {
        try {
            Method getter = match.getClass().getMethod("getGroupId");
            Object value = getter.invoke(match);
            if (value instanceof Integer) {
                return isTrendingGroup(((Integer) value).intValue());
            }
        } catch (Throwable ignored) {
        }
        try {
            String text = String.valueOf(match);
            int index = text.indexOf("mGroupId=");
            if (index >= 0) {
                int start = index + "mGroupId=".length();
                int end = start;
                while (end < text.length()) {
                    char c = text.charAt(end);
                    if (c == '-' || (c >= '0' && c <= '9')) {
                        end++;
                    } else {
                        break;
                    }
                }
                if (end > start) {
                    return isTrendingGroup(Integer.parseInt(text.substring(start, end)));
                }
            }
        } catch (Throwable ignored) {
        }
        return false;
    }

    private static boolean isTrendingGroup(int groupId) {
        return groupId == GROUP_PREVIOUS_SEARCH_RELATED
                || groupId == GROUP_PREVIOUS_SEARCH_RELATED_ENTITY_CHIPS
                || groupId == GROUP_TRENDS
                || groupId == GROUP_TRENDS_ENTITY_CHIPS;
    }
}

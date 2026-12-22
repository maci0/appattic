#ifndef APPATTIC_UISTYLE_H
#define APPATTIC_UISTYLE_H

#include <QAccessible>
#include <QAction>
#include <QApplication>
#include <QComboBox>
#include <QFont>
#include <QFontDatabase>
#include <QFontMetrics>
#include <QIcon>
#include <QLabel>
#include <QMargins>
#include <QPalette>
#include <QSizePolicy>
#include <QStyle>
#include <QStyleOptionComboBox>
#include <QToolBar>
#include <QWidget>

#include <algorithm>
#include <cmath>
#include <initializer_list>

// Type roles on Linux. Every one is a font the desktop already names: the
// application font, the desktop's small font, its fixed-width font. The only
// change made to any of them is weight on a title and tabular figures on a
// size. No bundled face and no size of the app's own.

inline QFont aaBodyFont() {
    return QApplication::font();
}

/// Families the app names a script outside the Latin alphabet with, in the
/// order Qt should try them. The desktop fixed font is Latin on most
/// distributions, so a single-family QFont has no glyph to draw for a CJK,
/// Arabic, or Cyrillic character and Qt paints the tofu box instead. Each
/// candidate is checked against the font database, so an uninstalled family
/// costs nothing.
inline QStringList aaScriptFallbackFamilies() {
    static const QStringList candidates = {
        QStringLiteral("Noto Sans CJK SC"),
        QStringLiteral("Noto Sans CJK JP"),
        QStringLiteral("Noto Sans"),
        QStringLiteral("Noto Sans Arabic"),
        QStringLiteral("Noto Sans Hebrew"),
        QStringLiteral("Noto Sans Devanagari"),
        QStringLiteral("DejaVu Sans"),
    };
    const QStringList installed = QFontDatabase::families();
    QStringList out;
    for (const QString &fam : candidates) {
        if (installed.contains(fam, Qt::CaseInsensitive)) out << fam;
    }
    return out;
}

/// Keep the face, add the script fallbacks behind it. Qt picks per character,
/// so Latin text still draws in the fixed face and only the characters it
/// lacks come from the next family.
inline QFont aaWithScriptFallback(const QFont &f) {
    QFont out = f;
    QStringList fams;
    fams << f.family();
    for (const QString &fam : aaScriptFallbackFamilies()) {
        if (fam.compare(f.family(), Qt::CaseInsensitive) != 0) fams << fam;
    }
    out.setFamilies(fams);
    return out;
}

/// The desktop's own small font (KDE "Small", the platform theme's smallest
/// readable size elsewhere), for counts and hints under the text they explain.
inline QFont aaSmallFont() {
    return QFontDatabase::systemFont(QFontDatabase::SmallestReadableFont);
}

inline QFont aaTitleFont() {
    QFont f = QApplication::font();
    f.setWeight(QFont::DemiBold);
    return f;
}

inline QFont aaNumericFont() {
    QFont f = QApplication::font();
#if QT_VERSION >= QT_VERSION_CHECK(6, 7, 0)
    f.setFeature(QFont::Tag("tnum"), 1);
#endif
    return f;
}

inline QFont aaMonoFont() {
    // Paths are the widest user-supplied text in the app, and a CJK or
    // accented path is the normal case, not the exception.
    return aaWithScriptFallback(QFontDatabase::systemFont(QFontDatabase::FixedFont));
}

/// The style's layout margins, for a widget that sits flush in a zero-margin
/// column (a page under a toolbar) but carries text that must not touch the
/// window edge. A layout that owns its margins gets these from the style
/// already; this is for the label that has no layout of its own.
inline QMargins aaStyleMargins(const QWidget *w) {
    const QStyle *s = w ? w->style() : QApplication::style();
    return {
        s->pixelMetric(QStyle::PM_LayoutLeftMargin, nullptr, w),
        s->pixelMetric(QStyle::PM_LayoutTopMargin, nullptr, w),
        s->pixelMetric(QStyle::PM_LayoutRightMargin, nullptr, w),
        s->pixelMetric(QStyle::PM_LayoutBottomMargin, nullptr, w),
    };
}

/// An icon from the desktop's icon theme: the first freedesktop name it has,
/// else the style's own pixmap for the same action, so a session with no icon
/// theme installed still draws one.
inline QIcon aaThemeIcon(std::initializer_list<const char *> names, QStyle::StandardPixmap fallback) {
    for (const char *name : names) {
        const QIcon ic = QIcon::fromTheme(QLatin1String(name));
        if (!ic.isNull()) return ic;
    }
    return QApplication::style()->standardIcon(fallback);
}

/// Let a toolbar label give up width before the controls do.
///
/// A `QToolBar` that cannot fit its items does not shrink them: it moves the
/// tail into the "»" overflow chevron, and the first to go is whatever sits
/// rightmost. The rightmost items are the ones the user needs to act with, so
/// at the window's own minimum width they sat behind a chevron with nothing on
/// screen. A label that only restates the page may yield instead: `Ignored`
/// lets it elide down to `minPx` and no further, and the controls keep their
/// natural width.
///
/// `minPx` is a floor in real pixels, not a font metric, so a longer
/// translation elides instead of pushing the controls out again.
inline void aaElidableToolbarLabel(QLabel *label, int minPx = 120) {
    if (!label) return;
    label->setMinimumWidth(minPx);
    label->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
}

/// A combo's own minimum is the arrow and a couple of letters, so a toolbar
/// that is short on room draws "All" as "Al" instead of moving a later control
/// into the overflow. Hold the closed label at the width of its longest item.
inline void aaComboFitsLabel(QComboBox *box) {
    if (!box) return;
    box->setSizeAdjustPolicy(QComboBox::AdjustToContents);
    int text = 0;
    const QFontMetrics fm(box->font());
    for (int i = 0; i < box->count(); ++i)
        text = qMax(text, fm.horizontalAdvance(box->itemText(i)));
    QStyleOptionComboBox opt;
    opt.initFrom(box);
    // The style sizes the frame, arrow and padding around a label of that
    // width; sizeHint() before the widget is shown is the arrow plus a couple
    // of letters, which is how "All" was drawn as "Al".
    const QSize label(text, fm.height());
    box->setMinimumWidth(
        box->style()->sizeFromContents(QStyle::CT_ComboBox, &opt, label, box).width());
    box->setSizePolicy(QSizePolicy::Minimum, QSizePolicy::Fixed);
}

/// The width a toolbar needs before it starts hiding items into the overflow
/// chevron. A toolbar with a filler spacer absorbs the difference in that
/// spacer, so this is the sum of the real controls and nothing else. Measured
/// rather than hardcoded: the fonts differ per platform and the labels carry
/// locale-formatted counts, so a fixed number here would go stale the first
/// time a translation or a font changed it.
inline int aaToolbarContentWidth(const QToolBar *bar) {
    if (!bar) return 0;
    int total = 0;
    // widgetForAction takes a non-const action even on a const toolbar, so the
    // actions are copied rather than iterated by reference.
    const QList<QAction *> actions = bar->actions();
    for (QAction *a : actions) {
        QWidget *w = bar->widgetForAction(a);
        if (!w || !w->isWidgetType()) continue;
        // A filler spacer is the toolbar's slack: it has no content to show and
        // shrinks to nothing first, so it must not count toward the width the
        // window has to promise. An elidable label (Ignored) does have a floor
        // -- the minimumWidth aaElidableToolbarLabel set on it -- and the
        // toolbar will not shrink it past that, so the floor is what counts.
        if (w->sizePolicy().horizontalPolicy() == QSizePolicy::Ignored
            && w->minimumWidth() <= 0) {
            continue;
        }
        const int floor = w->minimumWidth();
        total += floor > 0 ? floor : w->sizeHint().width();
    }
    return total;
}

/// A toolbar search field is wide enough for this many characters.
constexpr int kSearchFieldChars = 28;

/// WCAG 1.4.3 body-text floor.
constexpr double kMinTextContrast = 4.5;
/// How many steps the placeholder colour takes on its way to the text colour.
constexpr int kPlaceholderMixSteps = 10;

inline double aaRelativeLuminance(const QColor &c) {
    const auto lin = [](double v) {
        return v <= 0.03928 ? v / 12.92 : std::pow((v + 0.055) / 1.055, 2.4);
    };
    return 0.2126 * lin(c.redF()) + 0.7152 * lin(c.greenF()) + 0.0722 * lin(c.blueF());
}

inline double aaContrast(const QColor &a, const QColor &b) {
    const double la = aaRelativeLuminance(a);
    const double lb = aaRelativeLuminance(b);
    return (std::max(la, lb) + 0.05) / (std::min(la, lb) + 0.05);
}

inline QColor aaMix(const QColor &from, const QColor &to, double t) {
    return QColor::fromRgbF(
        float(from.redF() + (to.redF() - from.redF()) * t),
        float(from.greenF() + (to.greenF() - from.greenF()) * t),
        float(from.blueF() + (to.blueF() - from.blueF()) * t)
    );
}

/// The palette with its placeholder text raised to the 4.5:1 floor on both
/// surfaces it is drawn on, window and view. This app uses the role for real
/// text (hints, empty states, secondary columns), not just for ghosted input
/// text, and a stock Qt placeholder measures about 3.7:1 on a light window.
/// The theme's own colour is kept when it already clears the floor; otherwise
/// it steps toward the theme's text colour until it does, so the hue stays the
/// theme's and the text still reads as the quieter of the two.
inline QPalette aaPaletteWithReadablePlaceholder(const QPalette &in) {
    QPalette p = in;
    for (const QPalette::ColorGroup g : {QPalette::Active, QPalette::Inactive}) {
        const QColor text = in.color(g, QPalette::Text);
        const QColor window = in.color(g, QPalette::Window);
        const QColor base = in.color(g, QPalette::Base);
        const QColor theme = in.color(g, QPalette::PlaceholderText);
        QColor ph = theme;
        for (int step = 1; step <= kPlaceholderMixSteps
             && std::min(aaContrast(ph, window), aaContrast(ph, base)) < kMinTextContrast;
             ++step) {
            ph = aaMix(theme, text, double(step) / kPlaceholderMixSteps);
        }
        p.setColor(g, QPalette::PlaceholderText, ph);
    }
    return p;
}

/// Speak a message the user did not ask for and cannot see change: a scan
/// failing, a run finishing, a folder trashed. The status bar already covers
/// routine progress; this is the one call for the messages that would
/// otherwise appear silently on a screen reader.
///
/// `QAccessible::updateAccessibility` is a no-op with no bridge running, so
/// this costs nothing in a session with no screen reader attached.
inline void aaAnnounce(QObject *obj, const QString &message) {
    if (!obj || message.isEmpty()) return;
#if QT_VERSION >= QT_VERSION_CHECK(6, 6, 0)
    QAccessibleAnnouncementEvent ev(obj, message);
    // Polite: these land beside whatever the user is doing rather than cutting
    // across it.
    ev.setPoliteness(QAccessible::AnnouncementPoliteness::Polite);
    QAccessible::updateAccessibility(&ev);
#else
    if (QAccessibleInterface *iface = QAccessible::queryAccessibleInterface(obj)) {
        iface->setText(QAccessible::Description, message);
    }
    QAccessibleEvent ev(obj, QAccessible::DescriptionChanged);
    QAccessible::updateAccessibility(&ev);
#endif
}

/// The same, interrupting: for a message the user must not miss, which in this
/// app is a failed scan and nothing else. `Alert` is a static role, so it
/// reaches assistive tech even where the widget carries no name of its own.
inline void aaAlert(QObject *obj, const QString &message) {
    if (!obj || message.isEmpty()) return;
    QAccessibleEvent ev(obj, QAccessible::Alert);
    QAccessible::updateAccessibility(&ev);
    aaAnnounce(obj, message);
}

#endif

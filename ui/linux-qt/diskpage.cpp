#include "diskpage.h"

#include "diskchart.h"
#include "diskusage.h"
#include "finding.h"
#include "uistyle.h"

#include <QAction>
#include <QApplication>
#include <QAtomicInteger>
#include <QCheckBox>
#include <QClipboard>
#include <QComboBox>
#include <QCoreApplication>
#include <QDesktopServices>
#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QFileDialog>
#include <QFileInfo>
#include <QFrame>
#include <QHash>
#include <QHBoxLayout>
#include <QHeaderView>
#include <QLabel>
#include <QLineEdit>
#include <QMenu>
#include <QMessageBox>
#include <QProgressBar>
#include <QSignalBlocker>
#include <QSizePolicy>
#include <QSplitter>
#include <QStackedWidget>
#include <QStyledItemDelegate>
#include <QThread>
#include <QTimer>
#include <QToolBar>
#include <QTreeWidget>
#include <QTreeWidgetItem>
#include <QTreeWidgetItemIterator>

/// Selected disk rows use the system highlight. Contents and Modified are
/// painted with the placeholder color, which stays gray on that blue unless
/// the delegate forces the on-accent color the findings lists already use.
class DiskRowDelegate : public QStyledItemDelegate {
public:
    explicit DiskRowDelegate(QObject *parent = nullptr) : QStyledItemDelegate(parent) {}

    void initStyleOption(QStyleOptionViewItem *option, const QModelIndex &index) const override {
        QStyledItemDelegate::initStyleOption(option, index);
        // Contents and Modified are secondary text. Reading the palette at
        // paint time keeps a light/dark switch on the 4.5:1 colour. A colour
        // copied onto the item when the row was built stays the old grey.
        QColor ink;
        if (option->state & QStyle::State_Selected) {
            ink = option->palette.color(QPalette::HighlightedText);
        } else if (index.column() == 3 || index.column() == 4) {
            ink = option->palette.color(QPalette::PlaceholderText);
        } else {
            return;
        }
        option->palette.setColor(QPalette::Text, ink);
        option->palette.setColor(QPalette::WindowText, ink);
        option->palette.setColor(QPalette::HighlightedText, ink);
        option->palette.setBrush(QPalette::Text, ink);
        option->palette.setBrush(QPalette::WindowText, ink);
        option->palette.setBrush(QPalette::HighlightedText, ink);
    }
};
#include <QUrl>
#include <QVBoxLayout>

#include <utility>

static QTreeWidgetItem *makeItem(DiskNode *n);

/// A yes/no dialog whose text is a directory name, not markup. `QMessageBox`
/// renders with `Qt::AutoText`, so a folder named `<b>Documents</b>` would show
/// as bold, and an `<a href=...>` as a link, in the alert that gates the move
/// to Trash: the user would approve text that is not the name of what is
/// trashed. Every name here comes off a directory listing.
static QMessageBox::StandardButton askPlain(
    QWidget *parent, const QString &title, const QString &text
) {
    QMessageBox box(
        QMessageBox::Question, title, text, QMessageBox::Yes | QMessageBox::No, parent
    );
    box.setTextFormat(Qt::PlainText);
    return box.exec() == QMessageBox::Yes ? QMessageBox::Yes : QMessageBox::No;
}
static QTreeWidgetItem *makeValueItem(
    const QString &name,
    const QString &path,
    qint64 apparent,
    qint64 allocated,
    qint64 items,
    qint64 mtime,
    bool isDir,
    bool unreadable,
    bool mountPoint
);
static void appendChildren(QTreeWidgetItem *parent, DiskNode *node, int depth);

/// The node a rebuilt tree holds at `path`, or nullptr when the path is gone.
/// A rescan after a trashed folder puts the user back in the folder they were
/// in, instead of at the root of a walk they did not ask to redo.
static DiskNode *findNodeByPath(DiskNode *node, const QString &path) {
    if (!node) return nullptr;
    if (node->path == path) return node;
    for (DiskNode *ch : node->children) {
        if (DiskNode *hit = findNodeByPath(ch, path)) return hit;
    }
    return nullptr;
}

/// How long the destructor waits for the scan thread before detaching it. The
/// walk tests the cancel flag between directories, so a normal stop returns at
/// once; a getdents64 on a hung network mount does not come back at all, and an
/// unbounded wait would freeze the GUI at quit.
static constexpr int kScanThreadDrainMs = 8000;

class DiskScanWorker : public QObject {
    Q_OBJECT
public:
    void setWanted(int token) { m_wanted.storeRelease(token); }
    void requestCancel() { m_wanted.storeRelease(0); }
    bool isCancelled() const { return m_wanted.loadAcquire() != m_token.loadAcquire(); }
    DiskNode *takeRoot() {
        DiskNode *r = m_root;
        m_root = nullptr;
        return r;
    }
    /* A scan that finished after the page stopped listening for it (the page
       was destroyed, so the queued `finished` never ran) leaves its tree here,
       and the page's own delete never sees it. */
    ~DiskScanWorker() override { delete m_root; }

public slots:
    void run(const QString &path, bool oneFs, int token) {
        m_token.storeRelease(token);
        delete m_root;
        m_root = nullptr;
        DiskScanOptions opts;
        opts.oneFileSystem = oneFs;
        opts.user = this;
        opts.cancelled = [](void *user) -> bool {
            return static_cast<DiskScanWorker *>(user)->isCancelled();
        };
        opts.progress = [](qint64 dirs, const QString &p, void *user) {
            auto *w = static_cast<DiskScanWorker *>(user);
            emit w->progress(w->m_token.loadAcquire(), dirs, p);
        };
        opts.dirDone = [](const DiskNode &n, void *user) {
            auto *w = static_cast<DiskScanWorker *>(user);
            emit w->dirDone(
                w->m_token.loadAcquire(),
                n.path,
                n.name,
                n.apparent,
                n.allocated,
                n.items,
                n.mtime
            );
        };
        if (isCancelled()) {
            emit scanStopped(token);
            return;
        }
        m_root = scanDiskTree(path, opts);
        if (isCancelled()) {
            delete m_root;
            m_root = nullptr;
            emit scanStopped(token);
            return;
        }
        emit finished(token);
    }

signals:
    /// `token` is the run that produced the event, not the one the page is
    /// showing. A rescan can start before a cancelled walk has drained, and the
    /// events of the old run are already sitting in the queue behind it.
    void progress(int token, qint64 dirs, const QString &path);
    /// One finished directory, as values: the tree it came from is owned by the
    /// scanning thread. Built-in types only, so the signal needs no metatype.
    void dirDone(
        int token,
        const QString &path,
        const QString &name,
        qint64 apparent,
        qint64 allocated,
        qint64 items,
        qint64 mtime
    );
    void finished(int token);
    void scanStopped(int token);

private:
    DiskNode *m_root = nullptr;
    QAtomicInteger<int> m_wanted{0};
    /// Read from the walk's worker threads on every cancellation check and on
    /// every streamed event, so it is atomic like the token it is compared to.
    QAtomicInteger<int> m_token{0};
};

class DiskPage::Impl {
public:
    QStackedWidget *stack = nullptr;
    QWidget *locations = nullptr;
    QToolBar *tools = nullptr;
    QWidget *scanPage = nullptr;
    QTreeWidget *volumes = nullptr;
    QTreeWidget *tree = nullptr;
    DiskChart *chart = nullptr;
    QLabel *crumb = nullptr;
    QLabel *status = nullptr;
    QLabel *progressLabel = nullptr;
    QProgressBar *progress = nullptr;
    QAction *stopAct = nullptr;
    QAction *rescanAct = nullptr;
    QAction *upAct = nullptr;
    QAction *openAct = nullptr;
    QAction *trashAct = nullptr;
    QComboBox *chartMode = nullptr;
    QComboBox *sizeMode = nullptr;
    QCheckBox *oneFs = nullptr;
    QLineEdit *search = nullptr;
    QAction *devicesAct = nullptr;
    QAction *backAct = nullptr;
    QThread *thread = nullptr;
    DiskScanWorker *worker = nullptr;
    DiskNode *root = nullptr;
    DiskNode *selected = nullptr;
    QString scanPath;
    /// Where the rebuilt tree should put the user back to. Set only by a
    /// rescan the user did not ask for, so a plain Rescan still opens at the
    /// root the way it always has.
    QString resumePath;
    QString filter;
    bool allocated = true;
    int scanToken = 0;
    int streamedRows = 0;
    bool streamedBeforeFinish = false;
    /// -1 while the tree is unfiltered, else the number of search matches. Drives
    /// the "no folders match" status so a blank tree always has an explanation.
    int filterMatches = -1;
    /// The ring chart paints from a DiskNode tree, and the real one only exists
    /// when the walk ends, so the page keeps its own from the folders that have
    /// finished. Freed with `delete`, which takes the children.
    DiskNode *streamRoot = nullptr;
    int streamedSegments = 0;
    /// Running totals of what has streamed in, so a `dirDone` event adds its
    /// own folder instead of re-reading every row already there. Reset with the
    /// rest of the streaming state in `startScan`.
    StreamTotals streamTotals;
    /// The streamed folder each finished path already has a node for, so a
    /// second `dirDone` for the same folder updates it rather than scanning the
    /// whole segment list for a matching path. The key is the path as the walk
    /// spells it, the same string the linear search compared.
    QHash<QString, DiskNode *> streamNodes;

    /// Frees the placeholder tree; the segment count stays for the gate.
    void dropStreamRoot() {
        delete streamRoot;
        streamRoot = nullptr;
        streamNodes.clear();
    }

    DiskNode *nodeFromItem(QTreeWidgetItem *it) const {
        if (!it) return nullptr;
        return static_cast<DiskNode *>(it->data(0, Qt::UserRole).value<void *>());
    }
};

DiskPage::DiskPage(QWidget *parent) : QWidget(parent), d(new Impl) {
    auto *lay = new QVBoxLayout(this);
    lay->setContentsMargins(0, 0, 0, 0);
    lay->setSpacing(0);
    d->stack = new QStackedWidget;
    lay->addWidget(d->stack, 1);

    d->locations = new QWidget;
    auto *lv = new QVBoxLayout(d->locations);
    lv->setContentsMargins(0, 0, 0, 0);
    lv->setSpacing(0);
    auto *scanBar = new QToolBar;
    scanBar->setMovable(false);
    scanBar->setFloatable(false);
    scanBar->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
    scanBar->setContextMenuPolicy(Qt::PreventContextMenu);
    d->backAct = scanBar->addAction(
        aaThemeIcon({"go-previous"}, QStyle::SP_ArrowBack), QStringLiteral("Back"));
    d->backAct->setToolTip(QStringLiteral("Return to the disk scan in progress"));
    d->backAct->setVisible(false);
    QAction *homeAct = scanBar->addAction(
        aaThemeIcon({"user-home", "go-home"}, QStyle::SP_DirHomeIcon), QStringLiteral("Scan Home"));
    QAction *folderAct = scanBar->addAction(
        aaThemeIcon({"folder-open", "document-open-folder"}, QStyle::SP_DirOpenIcon),
        QStringLiteral("Scan Folder"));
    QAction *fsAct = scanBar->addAction(
        aaThemeIcon({"drive-harddisk"}, QStyle::SP_DriveHDIcon), QStringLiteral("Scan File System"));
    QAction *remoteAct = scanBar->addAction(
        aaThemeIcon({"folder-remote", "network-server"}, QStyle::SP_DriveNetIcon),
        QStringLiteral("Scan Remote"));
    homeAct->setToolTip(QStringLiteral("Scan your home folder"));
    folderAct->setToolTip(QStringLiteral("Scan a local folder, including FUSE or network mounts"));
    fsAct->setToolTip(QStringLiteral("Scan the root file system without crossing into other devices"));
    remoteAct->setToolTip(QStringLiteral("Scan a mounted network folder (sshfs, SMB, gvfs)"));
    lv->addWidget(scanBar);
    auto *intro = new QLabel(
        QStringLiteral("Scan a folder or storage device. Double-click a row to scan it.")
    );
    intro->setWordWrap(true);
    intro->setForegroundRole(QPalette::PlaceholderText);
    intro->setContentsMargins(aaStyleMargins(intro));
    lv->addWidget(intro);
    d->volumes = new QTreeWidget;
    d->volumes->setColumnCount(6);
    d->volumes->setHeaderLabels({
        QStringLiteral("Name"),
        QStringLiteral("Location"),
        QStringLiteral("Type"),
        QStringLiteral("Size"),
        QStringLiteral("Used"),
        QStringLiteral("Available"),
    });
    d->volumes->setRootIsDecorated(false);
    d->volumes->setUniformRowHeights(true);
    d->volumes->setSelectionMode(QAbstractItemView::SingleSelection);
    // The column headers are read per cell, but the table itself had no name,
    // so reaching it announced a bare "table".
    d->volumes->setAccessibleName(QStringLiteral("Disks and folders to scan"));
    d->volumes->setAccessibleDescription(
        QStringLiteral("Select a disk or folder, then press Enter to scan it.")
    );
    d->volumes->header()->setStretchLastSection(false);
    // Size every column to its text. A stretched Name column parked the path
    // at the far side of the window, a blank field away from the name.
    for (int c = 0; c < 6; ++c) {
        d->volumes->header()->setSectionResizeMode(c, QHeaderView::ResizeToContents);
    }
    d->volumes->header()->setHighlightSections(false);
    d->volumes->setFrameShape(QFrame::NoFrame);
    d->volumes->setTextElideMode(Qt::ElideRight);
    if (QTreeWidgetItem *head = d->volumes->headerItem()) {
        for (int c = 3; c <= 5; ++c) {
            head->setTextAlignment(c, Qt::AlignTrailing | Qt::AlignVCenter);
        }
    }
    lv->addWidget(d->volumes, 1);
    d->stack->addWidget(d->locations);

    d->scanPage = new QWidget;
    auto *sv = new QVBoxLayout(d->scanPage);
    sv->setContentsMargins(0, 0, 0, 0);
    sv->setSpacing(0);
    auto *tools = new QToolBar;
    d->tools = tools;
    tools->setMovable(false);
    tools->setFloatable(false);
    tools->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);
    tools->setContextMenuPolicy(Qt::PreventContextMenu);
    d->crumb = new QLabel;
    // The breadcrumb is a path read off the filesystem, and "Qt::AutoText"
    // would render a directory named "<i>" as markup instead of as a name.
    d->crumb->setTextFormat(Qt::PlainText);
    d->crumb->setTextInteractionFlags(Qt::TextSelectableByMouse);
    d->crumb->setAccessibleName(QStringLiteral("Folder shown"));
    d->chartMode = new QComboBox;
    d->chartMode->setToolTip(QStringLiteral("How the size chart draws the folders"));
    d->chartMode->setAccessibleName(QStringLiteral("Chart style"));
    d->chartMode->addItem(QStringLiteral("Rings"), int(DiskChart::Mode::Rings));
    d->chartMode->addItem(QStringLiteral("Treemap"), int(DiskChart::Mode::Treemap));
    d->sizeMode = new QComboBox;
    d->sizeMode->setToolTip(
        QStringLiteral("Allocated counts blocks on disk; apparent counts file lengths")
    );
    d->sizeMode->setAccessibleName(QStringLiteral("Size measured"));
    d->sizeMode->addItem(QStringLiteral("Allocated"), 1);
    d->sizeMode->addItem(QStringLiteral("Apparent"), 0);
    aaComboFitsLabel(d->chartMode);
    aaComboFitsLabel(d->sizeMode);
    d->oneFs = new QCheckBox(QStringLiteral("This file system only"));
    d->oneFs->setChecked(true);
    // The two mode pickers beside it redraw the tree as they change; this one
    // only sets what the next walk does, so say so instead of letting the
    // toggle look broken.
    d->oneFs->setToolTip(
        QStringLiteral("Sets what the next scan reads. Press Rescan to scan again with it.")
    );
    d->search = new QLineEdit;
    d->search->setPlaceholderText(QStringLiteral("Search"));
    d->search->setClearButtonEnabled(true);
    d->search->setMaximumWidth(d->search->fontMetrics().averageCharWidth() * kSearchFieldChars);
    d->search->setToolTip(QStringLiteral("Filter the scanned folders by name or path"));
    // A placeholder is a hint that disappears as soon as the box has text, so
    // it names the field to a screen reader only while the field is empty.
    // "Search" on its own also does not say what is searched.
    d->search->setAccessibleName(QStringLiteral("Search scanned folders"));
    d->devicesAct = tools->addAction(
        aaThemeIcon({"go-previous"}, QStyle::SP_ArrowBack), QStringLiteral("Devices"));
    d->devicesAct->setToolTip(QStringLiteral("Back to the device and folder list"));
    tools->addWidget(d->crumb);
    auto *diskSpacer = new QWidget;
    diskSpacer->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Preferred);
    tools->addWidget(diskSpacer);
    /* This toolbar carries eleven controls and the breadcrumb, which is the
       one item on it that only repeats where the tree and the chart already
       show. A toolbar drops its rightmost items into the overflow chevron
       when it cannot fit them, so at the default window width the size pickers,
       the file-system checkbox and the search field went behind a chevron: the
       chart could not be restyled, the next scan's scope could not be changed,
       and there was no search box on screen to type into. The breadcrumb
       elides instead; the label is selectable and the page status line under
       the tree prints the same path, so nothing is lost by shortening it. */
    aaElidableToolbarLabel(d->crumb, 140);
    d->stopAct = tools->addAction(
        aaThemeIcon({"process-stop"}, QStyle::SP_BrowserStop), QStringLiteral("Stop"));
    d->rescanAct = tools->addAction(
        aaThemeIcon({"view-refresh"}, QStyle::SP_BrowserReload), QStringLiteral("Rescan"));
    d->upAct = tools->addAction(
        aaThemeIcon({"go-up"}, QStyle::SP_FileDialogToParent), QStringLiteral("Up"));
    d->openAct = tools->addAction(
        aaThemeIcon({"document-open-folder", "folder-open"}, QStyle::SP_DirOpenIcon),
        QStringLiteral("Open"));
    d->trashAct = tools->addAction(
        aaThemeIcon({"user-trash", "edit-delete"}, QStyle::SP_TrashIcon),
        QStringLiteral("Move to Trash"));
    // Low priority drops the label beside the icon, the way a file manager's
    // navigation buttons show, so the toolbar fits the default window. The
    // label stays in the tooltip and the accessible name. Move to Trash keeps
    // its label: a destructive verb should not be an icon alone.
    for (QAction *a : {d->stopAct, d->rescanAct, d->upAct, d->openAct}) {
        a->setPriority(QAction::LowPriority);
    }
    tools->addSeparator();
    tools->addWidget(d->chartMode);
    tools->addWidget(d->sizeMode);
    tools->addWidget(d->oneFs);
    tools->addWidget(d->search);
    sv->addWidget(tools);
    auto *prog = new QWidget;
    auto *ph = new QHBoxLayout(prog);
    d->progress = new QProgressBar;
    d->progress->setRange(0, 0);
    d->progress->setTextVisible(false);
    d->progressLabel = new QLabel;
    // Both this and `status` carry a path read off the filesystem, which is
    // not markup.
    d->progressLabel->setTextFormat(Qt::PlainText);
    d->progressLabel->setForegroundRole(QPalette::PlaceholderText);
    ph->addWidget(d->progress, 1);
    ph->addWidget(d->progressLabel, 2);
    sv->addWidget(prog);
    d->progress->hide();
    d->progressLabel->hide();

    auto *split = new QSplitter(Qt::Horizontal);
    d->tree = new QTreeWidget;
    d->tree->setItemDelegate(new DiskRowDelegate(d->tree));
    d->tree->setColumnCount(5);
    d->tree->setHeaderLabels({
        QStringLiteral("Name"),
        QStringLiteral("Size"),
        QStringLiteral("Allocated"),
        QStringLiteral("Contents"),
        QStringLiteral("Modified"),
    });
    d->tree->setUniformRowHeights(true);
    d->tree->setSelectionMode(QAbstractItemView::SingleSelection);
    d->tree->header()->setStretchLastSection(true);
    d->tree->setFrameShape(QFrame::NoFrame);
    d->tree->setTextElideMode(Qt::ElideRight);
    d->tree->setContextMenuPolicy(Qt::CustomContextMenu);
    d->tree->setAccessibleName(QStringLiteral("Scanned folders"));
    if (QTreeWidgetItem *head = d->tree->headerItem()) {
        head->setTextAlignment(1, Qt::AlignTrailing | Qt::AlignVCenter);
        head->setTextAlignment(2, Qt::AlignTrailing | Qt::AlignVCenter);
    }
    d->chart = new DiskChart;
    split->addWidget(d->tree);
    split->addWidget(d->chart);
    split->setStretchFactor(0, 1);
    split->setStretchFactor(1, 1);
    sv->addWidget(split, 1);
    d->status = new QLabel;
    d->status->setTextFormat(Qt::PlainText);
    d->status->setContentsMargins(aaStyleMargins(d->status));
    d->status->setForegroundRole(QPalette::PlaceholderText);
    d->status->setAccessibleName(QStringLiteral("Disk scan status"));
    sv->addWidget(d->status);
    d->stack->addWidget(d->scanPage);

    d->thread = new QThread(this);
    d->worker = new DiskScanWorker;
    d->worker->moveToThread(d->thread);
    d->thread->start();

    connect(homeAct, &QAction::triggered, this, &DiskPage::scanHome);
    connect(folderAct, &QAction::triggered, this, &DiskPage::scanFolder);
    connect(fsAct, &QAction::triggered, this, &DiskPage::scanFilesystem);
    connect(remoteAct, &QAction::triggered, this, &DiskPage::scanRemote);
    connect(d->backAct, &QAction::triggered, this, [this] { showScan(); });
    connect(d->devicesAct, &QAction::triggered, this, [this] { showLocations(); });
    connect(d->volumes, &QTreeWidget::itemActivated, this, [this](QTreeWidgetItem *it, int) {
        if (!it) return;
        startScan(it->data(1, Qt::UserRole).toString());
    });
    // A double click is what the rest of the app drills in with, and the intro
    // line now promises it. `itemActivated` above keeps Enter working.
    connect(d->volumes, &QTreeWidget::itemDoubleClicked, this, [this](QTreeWidgetItem *it, int) {
        if (!it) return;
        startScan(it->data(1, Qt::UserRole).toString());
    });
    connect(d->stopAct, &QAction::triggered, this, [this] { stopScan(); });
    connect(d->rescanAct, &QAction::triggered, this, [this] { rescan(); });
    connect(d->upAct, &QAction::triggered, this, [this] { goUp(); });
    connect(d->openAct, &QAction::triggered, this, [this] { openSelected(); });
    connect(d->trashAct, &QAction::triggered, this, [this] { trashSelected(); });
    connect(d->chartMode, &QComboBox::currentIndexChanged, this, [this] {
        d->chart->setMode(DiskChart::Mode(d->chartMode->currentData().toInt()));
    });
    connect(d->sizeMode, &QComboBox::currentIndexChanged, this, [this] {
        d->allocated = d->sizeMode->currentData().toInt() != 0;
        orderScannedDiskTree(d->root, d->allocated);
        d->chart->setAllocated(d->allocated);
        fillTree();
    });
    connect(d->search, &QLineEdit::textChanged, this, [this](const QString &t) {
        d->filter = t;
        fillTreeFiltered();
    });
    connect(d->tree, &QTreeWidget::currentItemChanged, this, [this](QTreeWidgetItem *it, QTreeWidgetItem *) {
        // A single click selects. Opening the folder is Enter or a double
        // click: doing it here moved the chart and the breadcrumb onto a child
        // while the tree still listed the parent.
        selectNode(d->nodeFromItem(it));
    });
    connect(d->tree, &QTreeWidget::itemExpanded, this, [this](QTreeWidgetItem *it) {
        DiskNode *n = d->nodeFromItem(it);
        if (!n || it->childCount() > 0) return;
        appendChildren(it, n, 10);
    });
    connect(d->tree, &QTreeWidget::itemActivated, this, [this](QTreeWidgetItem *it, int) {
        DiskNode *n = d->nodeFromItem(it);
        if (!n || !n->isDir) return;
        // Enter and a double click open the folder. The chart, the breadcrumb
        // and the tree then name that folder.
        d->chart->setView(n);
        fillTree();
        selectNode(n);
    });
    connect(d->tree, &QTreeWidget::customContextMenuRequested, this, [this](const QPoint &pos) {
        QTreeWidgetItem *it = d->tree->itemAt(pos);
        if (it) d->tree->setCurrentItem(it);
        QMenu m(d->tree);
        m.addAction(QStringLiteral("Open"), this, [this] { openSelected(); });
        m.addAction(QStringLiteral("Copy Path"), this, [this] { copyPath(); });
        if (diskTrashAllowed(m_scanning, d->selected, d->root)) {
            m.addAction(QStringLiteral("Move to Trash"), this, [this] { trashSelected(); });
        }
        if (d->selected && d->selected->isDir) {
            m.addAction(QStringLiteral("Scan This Folder"), this, [this] {
                if (d->selected) startScan(d->selected->path);
            });
        }
        m.exec(d->tree->mapToGlobal(pos));
    });
    connect(d->chart, &DiskChart::nodeActivated, this, [this](DiskNode *n) {
        if (!n) return;
        // The chart has already moved its view for a folder drill or a click
        // on the centre that goes up. The tree follows, or it keeps listing
        // the folder the chart just left.
        if (d->filter.trimmed().isEmpty()) {
            DiskNode *view = d->chart->viewRoot();
            if (view && d->nodeFromItem(d->tree->topLevelItem(0)) != view) fillTree();
        }
        {
            const QSignalBlocker block(d->tree);
            QTreeWidgetItemIterator it(d->tree);
            while (*it) {
                if (d->nodeFromItem(*it) == n) {
                    d->tree->setCurrentItem(*it);
                    break;
                }
                ++it;
            }
        }
        selectNode(n);
    });
    // The chart and the tree show the same folders. Driving one with the
    // keyboard and reading the other is the norm (chart keys, tree for a
    // screen reader), so moving the chart's cursor selects the matching tree
    // row. The blocker keeps that selection from being read as a new click.
    connect(d->chart, &DiskChart::nodeFocused, this, [this](DiskNode *n) {
        if (!n) return;
        {
            const QSignalBlocker block(d->tree);
            QTreeWidgetItemIterator it(d->tree);
            while (*it) {
                if (d->nodeFromItem(*it) == n) {
                    d->tree->setCurrentItem(*it);
                    break;
                }
                ++it;
            }
        }
        selectNode(n);
    });
    connect(d->worker, &DiskScanWorker::progress, this, [this](int token, qint64 dirs, const QString &path) {
        if (token != d->scanToken) return;
        // The scanned path is under the account home, so it carries the
        // account name. The status text is what leaves the window (status bar,
        // screenshot), so it names the folder as `~/...`; the tree keeps the
        // full path where the user asked for it.
        const QString label = localeCount(dirs)
            + QStringLiteral(" folders · ")
            + redactHomePaths(path);
        d->progressLabel->setText(label);
        d->status->setText(label);
        emit statusMessage(QStringLiteral("Scanning disk usage · ") + label);
        // Progress lands in the status bar, which assistive tech already
        // watches; the page's own status label is what a screen reader reads
        // when focus is anywhere on this page.
        d->status->setAccessibleDescription(label);
    });
    connect(d->worker, &DiskScanWorker::dirDone, this,
            [this](int token, const QString &path, const QString &name, qint64 apparent,
                   qint64 allocated, qint64 items, qint64 mtime) {
                if (token != d->scanToken) return;
                if (!m_scanning || d->root) return;
                // Only the rows the finished tree shows directly under the root.
                const int slash = path.lastIndexOf(QLatin1Char('/'));
                const QString parent = slash > 0 ? path.left(slash) : QStringLiteral("/");
                // Both sides are filesystem text, so compare them the way the
                // rest of the UI does (see pathIdentityKey in finding.cpp). A
                // raw code-unit `!=` misses the match under an exFAT or SMB
                // mount that hands back an NFD spelling of a root the path bar
                // spelled NFC, and the tree comes up empty with no error.
                if (pathIdentityKey(parent) != pathIdentityKey(d->scanPath)) return;
                QTreeWidgetItem *top = d->tree->topLevelItem(0);
                if (!top) {
                    QString label = QFileInfo(d->scanPath).fileName();
                    if (label.isEmpty()) label = d->scanPath;
                    top = new QTreeWidgetItem(d->tree);
                    top->setText(0, label);
                    top->setToolTip(0, plainTooltip(d->scanPath));
                    top->setExpanded(true);
                }
                QTreeWidgetItem *item = makeValueItem(
                    name, path, apparent, allocated, items, mtime, true, false, false
                );
                item->setFont(1, aaNumericFont());
                item->setFont(2, aaNumericFont());
                item->setTextAlignment(1, Qt::AlignTrailing | Qt::AlignVCenter);
                item->setTextAlignment(2, Qt::AlignTrailing | Qt::AlignVCenter);
                item->setData(1, Qt::UserRole, apparent);
                item->setData(2, Qt::UserRole, allocated);
                item->setData(3, Qt::UserRole, items);
                // Inserted in descending apparent size, so the rows are
                // ordered as they stream in with no re-sort. The finished
                // tree sorts on the selected metric, so its order can differ
                // from these rows, and the ring chart below sorts on the
                // selected metric too.
                int at = top->childCount();
                for (int i = 0; i < top->childCount(); ++i) {
                    if (apparent > top->child(i)->data(1, Qt::UserRole).toLongLong()) {
                        at = i;
                        break;
                    }
                }
                top->insertChild(at, item);
                d->streamedRows += 1;
                // The totals are running, not recomputed: every row this
                // stream has shown is counted once, when it arrived.
                d->streamTotals.add(apparent, allocated, items);
                const qint64 sumApparent = d->streamTotals.apparent;
                const qint64 sumAllocated = d->streamTotals.allocated;
                const qint64 sumItems = d->streamTotals.items;
                // Placeholder root row: the totals of what has arrived so far.
                // `diskContentsLabel` counts the node itself, and the walk
                // counts the scan root as one entry, so the streamed total
                // needs that one: without it a folder whose first finished
                // child has arrived reads "Empty" until the scan ends.
                top->setText(1, humanSize(sumApparent));
                top->setText(2, humanSize(sumAllocated));
                top->setText(3, diskContentsLabel(sumItems + 1, true));
                // Ring chart: one segment per finished folder, live.
                if (!d->streamRoot) {
                    d->streamRoot = new DiskNode;
                    QString label = QFileInfo(d->scanPath).fileName();
                    if (label.isEmpty()) label = d->scanPath;
                    d->streamRoot->name = label;
                    d->streamRoot->path = d->scanPath;
                    d->streamRoot->isDir = true;
                }
                DiskNode *kid = d->streamNodes.value(path, nullptr);
                if (!kid) {
                    kid = new DiskNode;
                    kid->path = path;
                    kid->isDir = true;
                    d->streamRoot->children.append(kid);
                    d->streamNodes.insert(path, kid);
                }
                kid->name = name;
                kid->apparent = apparent;
                kid->allocated = allocated;
                kid->items = items;
                kid->mtime = mtime;
                d->streamRoot->apparent = sumApparent;
                d->streamRoot->allocated = sumAllocated;
                orderScannedDiskTree(d->streamRoot, d->allocated);
                d->streamedSegments = d->streamRoot->children.size();
                d->chart->setRoot(d->streamRoot);
                updateChrome();
            });
    connect(d->worker, &DiskScanWorker::finished, this, [this](int token) {
        if (token != d->scanToken) return;
        DiskNode *tree = d->worker->takeRoot();
        m_scanning = false;
        d->streamedBeforeFinish = d->streamedRows > 0;
        d->dropStreamRoot();
        d->chart->setRoot(nullptr);
        d->tree->clear();
        delete d->root;
        d->root = tree;
        orderScannedDiskTree(d->root, d->allocated);
        d->selected = d->root;
        d->progress->hide();
        d->progressLabel->hide();
        d->chart->setRoot(d->root);
        /* A rescan follows a trashed folder, and it used to hand the user the
           root of a walk they had already done, with the folder they were
           standing in nowhere on screen. `setRoot` above repoints the view at
           the root, so the resume has to come after it or it is undone. A
           plain Rescan leaves `resumePath` empty and opens at the root as it
           always has. */
        if (DiskNode *stay = findNodeByPath(tree, d->resumePath)) {
            d->chart->setView(stay);
            d->selected = stay;
        }
        d->resumePath.clear();
        fillTree();
        updateChrome();
        emit statusMessage(QStringLiteral("Disk scan finished"));
        aaAnnounce(d->status, d->status->text().isEmpty()
            ? QStringLiteral("Disk scan finished.") : d->status->text());
    });
    connect(d->worker, &DiskScanWorker::scanStopped, this, [this](int token) {
        if (token != d->scanToken) return;
        m_scanning = false;
        d->progress->hide();
        d->progressLabel->hide();
        updateChrome();
        // The rows the walk had finished are still on screen, and a blank line
        // under them reads as an empty scan rather than a cancelled one.
        d->status->setText(
            d->streamedRows > 0
                ? QStringLiteral("Scan stopped. %1 folders measured so far.").arg(
                    localeCount(d->streamedRows)
                )
                : QStringLiteral("Scan stopped before any folder finished.")
        );
        emit statusMessage(QStringLiteral("Disk scan stopped"));
        aaAnnounce(d->status, d->status->text());
    });

    auto *volTimer = new QTimer(this);
    volTimer->setInterval(5000);
    connect(volTimer, &QTimer::timeout, this, [this] {
        if (d->stack->currentWidget() == d->locations && !m_scanning) refreshVolumes();
    });
    volTimer->start();
    // Sets the Back button's first state too: hidden until a scan exists.
    showLocations();
    updateChrome();
}

DiskPage::~DiskPage() {
    if (d->worker) d->worker->requestCancel();
    bool stopped = true;
    if (d->thread) {
        d->thread->quit();
        stopped = d->thread->wait(kScanThreadDrainMs);
    }
    if (!stopped) {
        /* The scan thread still owns its tree and the worker it is running on.
           Deleting either from here would free a tree under the walk, and
           ~QObject would delete a running QThread, so both are detached and
           left to the process exit. */
        d->thread->setParent(nullptr);
        delete d;
        return;
    }
    d->chart->setRoot(nullptr);
    d->tree->clear();
    delete d->root;
    // A scan stopped before it finished keeps its placeholder chart tree, and
    // the next scan is the only other thing that drops it.
    d->dropStreamRoot();
    delete d->worker;
    delete d;
}

void DiskPage::scanHome() { startScan(QDir::homePath()); }

void DiskPage::scanFolder() {
    const QString path = QFileDialog::getExistingDirectory(
        this,
        QStringLiteral("Scan folder"),
        QDir::homePath()
    );
    if (!path.isEmpty()) startScan(path);
}

void DiskPage::scanFilesystem() { startScan(QStringLiteral("/")); }

void DiskPage::scanRemote() {
    // A session's network mounts live in `$XDG_RUNTIME_DIR/gvfs`, so an unset
    // variable means `~/.gvfs` and not `/gvfs`: appending to an empty value
    // named a root that is not a session's, and left the `~/.gvfs` fallback
    // below unreachable. A relative or padded value is read as unset, the way
    // the other XDG variables are read in `Sources/AppAtticScan/Paths.swift`
    // and `core/host/hostexec.c`, trailing separator included.
    const QString runtimeDir = QString::fromUtf8(qgetenv("XDG_RUNTIME_DIR")).trimmed();
    QString gvfs = QDir::homePath() + QStringLiteral("/.gvfs");
    if (QDir::isAbsolutePath(runtimeDir)) {
        QString root = runtimeDir;
        while (root.size() > 1 && root.endsWith(QLatin1Char('/'))) root.chop(1);
        gvfs = root.endsWith(QLatin1Char('/'))
            ? root + QStringLiteral("gvfs")
            : root + QStringLiteral("/gvfs");
    }
    QString start = QDir::homePath();
    if (QDir(gvfs).exists()) start = gvfs;
    else if (QDir(QStringLiteral("/mnt")).exists()) start = QStringLiteral("/mnt");
    const QString path = QFileDialog::getExistingDirectory(
        this,
        QStringLiteral("Scan mounted network folder"),
        start
    );
    if (!path.isEmpty()) startScan(path);
}

void DiskPage::refreshVolumes() {
    QString selectedPath;
    if (QTreeWidgetItem *cur = d->volumes->currentItem()) {
        selectedPath = cur->data(1, Qt::UserRole).toString();
    }
    d->volumes->clear();
    const QVector<DiskVolume> vols = listDiskVolumes();
    QVector<QString> paths;
    paths.reserve(vols.size());
    for (const DiskVolume &v : vols) paths.append(v.rootPath);
    const int restoreAt = volumeRowToReselect(selectedPath, paths);
    int index = 0;
    QTreeWidgetItem *restore = nullptr;
    for (const DiskVolume &v : vols) {
        auto *it = new QTreeWidgetItem(d->volumes);
        if (index == restoreAt) restore = it;
        ++index;
        QString name = v.name;
        if (v.isHome && !v.isRoot) name += QStringLiteral(" (Home)");
        it->setText(0, name);
        it->setText(1, v.rootPath);
        it->setText(2, v.fileSystem);
        it->setText(3, humanSize(v.bytesTotal));
        const qint64 used = volumeUsedBytes(v.bytesTotal, v.bytesAvailable);
        it->setText(4, humanSize(used));
        it->setText(5, humanSize(v.bytesAvailable));
        it->setData(1, Qt::UserRole, v.rootPath);
        it->setToolTip(1, plainTooltip(v.device));
        const QFont nums = aaNumericFont();
        it->setFont(3, nums);
        it->setFont(4, nums);
        it->setFont(5, nums);
        it->setTextAlignment(3, Qt::AlignTrailing | Qt::AlignVCenter);
        it->setTextAlignment(4, Qt::AlignTrailing | Qt::AlignVCenter);
        it->setTextAlignment(5, Qt::AlignTrailing | Qt::AlignVCenter);
    }
    if (restore) d->volumes->setCurrentItem(restore);
    for (int i = 0; i < 6; ++i) d->volumes->resizeColumnToContents(i);
}

void DiskPage::startScan(const QString &path) {
    if (path.isEmpty()) return;
    d->scanToken += 1;
    d->worker->setWanted(d->scanToken);
    d->scanPath = path;
    m_scanning = true;
    d->streamedRows = 0;
    d->streamedSegments = 0;
    d->streamedBeforeFinish = false;
    d->streamTotals = StreamTotals();
    d->dropStreamRoot();
    showScan();
    d->progress->show();
    d->progressLabel->show();
    d->progressLabel->setText(redactHomePaths(path));
    d->status->setText(QStringLiteral("Scanning ") + redactHomePaths(path));
    d->chart->setRoot(nullptr);
    d->tree->clear();
    d->selected = nullptr;
    delete d->root;
    d->root = nullptr;
    updateChrome();
    const bool one = d->oneFs->isChecked();
    QMetaObject::invokeMethod(
        d->worker,
        "run",
        Qt::QueuedConnection,
        Q_ARG(QString, path),
        Q_ARG(bool, one),
        Q_ARG(int, d->scanToken)
    );
    emit statusMessage(QStringLiteral("Scanning disk usage · ") + redactHomePaths(path));
}

void DiskPage::stopScan() {
    if (!m_scanning) return;
    d->worker->requestCancel();
}

void DiskPage::rescan() {
    if (d->scanPath.isEmpty()) {
        showLocations();
        return;
    }
    startScan(d->scanPath);
}

void DiskPage::showEvent(QShowEvent *event) {
    QWidget::showEvent(event);
    d->backAct->setVisible(!d->scanPath.isEmpty() && d->stack->currentWidget() == d->locations);
}

void DiskPage::showLocations() {
    d->stack->setCurrentWidget(d->locations);
    // Only offer the way back once there is a scan to return to, so the button
    // never sits there as a dead control on a first visit.
    d->backAct->setVisible(!d->scanPath.isEmpty());
    refreshVolumes();
}

void DiskPage::showScan() {
    d->stack->setCurrentWidget(d->scanPage);
    d->backAct->setVisible(true);
}

/// A row built from values alone: the streaming path cannot touch the
/// DiskNode, which the scanning thread owns. The `unreadable` and
/// `mountPoint` flags are false while a scan streams, so a folder that is a
/// mount point or came back unreadable loses that suffix until the finished
/// tree redraws it.
static QTreeWidgetItem *makeValueItem(
    const QString &name,
    const QString &path,
    qint64 apparent,
    qint64 allocated,
    qint64 items,
    qint64 mtime,
    bool isDir,
    bool unreadable,
    bool mountPoint
) {
    auto *it = new QTreeWidgetItem;
    QString label = name;
    if (unreadable) label += QStringLiteral(" (unreadable)");
    if (mountPoint) label += QStringLiteral(" (other file system)");
    it->setText(0, label);
    it->setText(1, humanSize(apparent));
    it->setText(2, humanSize(allocated));
    it->setText(3, diskContentsLabel(items, isDir, unreadable, mountPoint));
    it->setText(4, diskModifiedLabel(mtime));
    it->setToolTip(0, plainTooltip(path));
    const QFont nums = aaNumericFont();
    it->setFont(1, nums);
    it->setFont(2, nums);
    it->setTextAlignment(1, Qt::AlignTrailing | Qt::AlignVCenter);
    it->setTextAlignment(2, Qt::AlignTrailing | Qt::AlignVCenter);
    return it;
}

static QTreeWidgetItem *makeItem(DiskNode *n) {
    QTreeWidgetItem *it = makeValueItem(
        n->name,
        n->path,
        n->apparent,
        n->allocated,
        n->items,
        n->mtime,
        n->isDir,
        n->unreadable,
        n->mountPoint
    );
    it->setData(0, Qt::UserRole, QVariant::fromValue(static_cast<void *>(n)));
    return it;
}

// `depth` is 0 for the initial fill, so the tree walks three levels on its own;
// an expanded row asks for its children with a depth past the limit, which
// loads one level and marks any deeper dir as expandable.
static void appendChildren(QTreeWidgetItem *parent, DiskNode *node, int depth) {
    for (DiskNode *ch : node->children) {
        QTreeWidgetItem *it = makeItem(ch);
        parent->addChild(it);
        if (!ch->isDir || ch->children.isEmpty()) continue;
        if (depth < 3) {
            appendChildren(it, ch, depth + 1);
        } else {
            it->setChildIndicatorPolicy(QTreeWidgetItem::ShowIndicator);
        }
    }
}

void DiskPage::fillTree() {
    if (diskStreamRowsStay(m_scanning, d->root != nullptr)) return;
    d->tree->clear();
    d->filterMatches = -1;
    if (!d->root) return;
    if (!d->filter.trimmed().isEmpty()) {
        fillTreeFiltered();
        return;
    }
    DiskNode *view = d->chart->viewRoot() ? d->chart->viewRoot() : d->root;
    QTreeWidgetItem *top = makeItem(view);
    d->tree->addTopLevelItem(top);
    appendChildren(top, view, 0);
    top->setExpanded(true);
    d->tree->setCurrentItem(top);
    for (int i = 0; i < 5; ++i) d->tree->resizeColumnToContents(i);
}

void DiskPage::fillTreeFiltered() {
    if (diskStreamRowsStay(m_scanning, d->root != nullptr)) return;
    d->tree->clear();
    if (!d->root) return;
    const QString q = searchFold(d->filter.trimmed());
    if (q.isEmpty()) {
        fillTree();
        return;
    }
    int matches = 0;
    const auto walk = [&](auto &&self, DiskNode *n) -> void {
        // `searchFold` on both sides, like the findings tables: a name off an
        // exFAT/NTFS/SMB mount arrives decomposed ("cafe" + U+0301) while the
        // search box gives the precomposed keystroke, and a raw
        // `contains(..., CaseInsensitive)` compares code units, so the row the
        // user typed a word for disappears.
        if (searchFold(n->name).contains(q) || searchFold(n->path).contains(q)) {
            d->tree->addTopLevelItem(makeItem(n));
            matches += 1;
        }
        for (DiskNode *ch : n->children) self(self, ch);
    };
    walk(walk, d->root);
    d->filterMatches = matches;
    updateChrome();
}

void DiskPage::selectNode(DiskNode *node) {
    if (d->selected == node) return;
    d->selected = node;
    updateChrome();
}

void DiskPage::openSelected() {
    DiskNode *n = d->selected;
    if (!n) return;
    QString path = n->path;
    if (!n->isDir) path = QFileInfo(path).absolutePath();
    if (!QDesktopServices::openUrl(QUrl::fromLocalFile(path))) {
        // "Copy Path" and "Move to Trash" both say what they did, and this
        // button was the one that could do nothing at all: with no handler
        // for the scheme the click left the window exactly as it was.
        QMessageBox box(
            QMessageBox::Warning,
            QStringLiteral("Open"),
            QStringLiteral("Could not open %1.").arg(redactHomePaths(path))
        );
        box.setTextFormat(Qt::PlainText);
        box.exec();
        return;
    }
    emit statusMessage(
        QStringLiteral("Opened %1.").arg(redactHomePaths(path))
    );
}

void DiskPage::copyPath() {
    if (!d->selected) return;
    QApplication::clipboard()->setText(d->selected->path);
    // The other two menu items say what they did. This one was silent, so a
    // paste that came out empty had nothing to explain it.
    emit statusMessage(
        QStringLiteral("Copied %1 to the clipboard.").arg(redactHomePaths(d->selected->path))
    );
}

void DiskPage::trashSelected() {
    if (!diskTrashAllowed(m_scanning, d->selected, d->root)) return;
    const QString path = d->selected->path;
    /* The rescan below re-walks the whole scan root, so on a home folder that
       is minutes of "Scanning…" the user agreed to without knowing, and the
       place they were standing in the tree is where they come back to. Say
       both, in the alert that gates it, rather than only in the status bar
       once the walk has already started. */
    const QString shown = redactHomePaths(path);
    const QString msg = d->selected->isDir
        ? QStringLiteral("Move “%1” to Trash?\n\nEverything in it goes too.\n\n"
                         "AppAttic will scan the disk again afterwards.")
              .arg(shown)
        : QStringLiteral("Move “%1” to Trash?\n\nAppAttic will scan the disk again afterwards.")
              .arg(shown);
    if (askPlain(this, QStringLiteral("Move to Trash"), msg) != QMessageBox::Yes) {
        return;
    }
    if (!QFile::moveToTrash(path)) {
        QMessageBox box(
            QMessageBox::Warning,
            QStringLiteral("Move to Trash"),
            QStringLiteral("Could not move %1 to Trash.").arg(redactHomePaths(path))
        );
        box.setTextFormat(Qt::PlainText);
        box.exec();
        return;
    }
    // Without this the window only says it is scanning again, and a user who
    // answered the alert has no confirmation the folder was trashed. It goes
    // out after the rescan, whose own "Scanning" message would replace it.
    const QString trashed = d->selected->name;
    /* The chart holds where the user was standing, and the trashed row is
       gone from the new tree, so the view root is the one folder that is both
       still there and where they were. */
    DiskNode *view = d->chart->viewRoot();
    d->resumePath = view ? view->path : QString();
    rescan();
    emit statusMessage(QStringLiteral("Moved %1 to Trash. Scanning again…").arg(trashed));
}

void DiskPage::goUp() {
    d->chart->goUp();
    DiskNode *view = d->chart->viewRoot();
    d->selected = view;
    fillTree();
    updateChrome();
}

void DiskPage::updateChrome() {
    const bool scanning = m_scanning;
    d->stopAct->setEnabled(scanning);
    d->rescanAct->setEnabled(!scanning && !d->scanPath.isEmpty());
    // Same busy state as the other scan controls: the walk reads this at its
    // start, so changing it mid-scan would promise something the run ignores.
    d->oneFs->setEnabled(!scanning);
    DiskNode *view = d->chart->viewRoot();
    d->upAct->setEnabled(!scanning && view && view->parent);
    d->openAct->setEnabled(d->selected);
    d->trashAct->setEnabled(diskTrashAllowed(scanning, d->selected, d->root));
    d->crumb->setText(view ? view->path : (d->scanPath.isEmpty() ? QStringLiteral("Devices") : d->scanPath));
    if (d->root && !scanning) {
        if (d->filterMatches >= 0) {
            // A filtered tree must not read as the whole scan, and an empty
            // result must not read as a broken one.
            d->status->setText(
                d->filterMatches == 0
                    ? QStringLiteral("No folders match “%1”.").arg(d->filter.trimmed())
                    : QStringLiteral("%1 folders match “%2”.")
                          .arg(localeCount(d->filterMatches))
                          .arg(d->filter.trimmed())
            );
        } else {
            d->status->setText(
                humanSize(d->root->metric(d->allocated))
                + QStringLiteral(" · ")
                + diskContentsLabel(d->root->items, true, d->root->unreadable)
                + ((d->root->unreadable || d->root->partial)
                       ? QStringLiteral(" · some folders could not be read")
                       : QString())
            );
        }
    } else if (scanning) {
        if (d->status->text().isEmpty() || d->status->text() == QLatin1String("Scanning")) {
            d->status->setText(
                d->scanPath.isEmpty()
                    ? QStringLiteral("Scanning disk usage")
                    : QStringLiteral("Scanning ") + d->scanPath
            );
        }
    } else {
        d->status->setText(QString());
    }
}

#include "diskpage.moc"

int DiskPage::requiredWidth() const {
    if (!d->tools) return 0;
    // The filler is the toolbar's slack, not a control: it has no size hint and
    // shrinks to nothing long before anything else, so it must not be counted
    // here or every page would look like it needed room for empty space.
    return aaToolbarContentWidth(d->tools);
}

int DiskPage::streamedRows() const { return d->streamedRows; }

int DiskPage::streamedSegments() const { return d->streamedSegments; }

bool DiskPage::streamedBeforeFinish() const { return d->streamedBeforeFinish; }

bool DiskPage::checkRescanResumes() {
    if (m_scanning || !d->root) return false;
    // The first subfolder of the scan root: somewhere the user can stand, and
    // something a rebuild has to carry the view to.
    DiskNode *stay = d->root->children.isEmpty() ? nullptr : d->root->children.first();
    if (!stay) return false;
    const QString where = stay->path;
    d->chart->setView(stay);
    if (d->chart->viewRoot() != stay) return false;
    // What trashing a folder does: rescan from the same root, and come back
    // to where the user was standing.
    d->resumePath = where;
    rescan();
    // The walk is threaded and its `finished` arrives on the event loop, so
    // the check has to keep that loop turning or it reads the view the scan
    // started from.
    QElapsedTimer timer;
    timer.start();
    while (m_scanning && timer.elapsed() < 60000) {
        QCoreApplication::processEvents(QEventLoop::AllEvents, 20);
    }
    if (m_scanning) return false;
    return d->chart->viewRoot() && d->chart->viewRoot()->path == where;
}

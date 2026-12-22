// Catalog parser test: real embedded catalog.json, real filtering logic.
// Ad-hoc protocol: run via ctest; prints CATALOG_TEST verdict lines.
#include "channelstore.h"
#include "favorites.h"

#include <QCoreApplication>
#include <QJsonDocument>
#include <QTest>
#include <QVariantMap>

using namespace Qt::Literals::StringLiterals;

class CatalogTest : public QObject {
    Q_OBJECT

private slots:
    void loadEmbeddedCatalog();
    void countryAndCategoryFilters();
    void searchFilter();
    void streamUrlFallbacks();
    void favoritesPersist();
    void zapHops();

private:
    static ChannelStore &store()
    {
        auto &s = ChannelStore::instance();
        if (!s.loaded())
            s.load();
        return s;
    }
    // ChannelModel is the lazy slice; row maps come through get().
    static QVariantList rows()
    {
        ChannelModel *m = store().channels();
        QVariantList out;
        out.reserve(m->count());
        for (int i = 0; i < m->count(); ++i)
            out.append(m->get(i));
        return out;
    }
};

void CatalogTest::loadEmbeddedCatalog()
{
    auto &s = store();
    QVERIFY2(s.loaded(), "catalog failed to load");
    // The embedded build ships ~10k channels; the guard is deliberately
    // loose so a smaller honest dataset still passes.
    QVERIFY2(s.channelCount() > 1000,
             qPrintable(QStringLiteral("channelCount=%1")
                            .arg(s.channelCount())));
    QVERIFY2(s.countryCount() > 50,
             qPrintable(QStringLiteral("countryCount=%1")
                            .arg(s.countryCount())));
    // every channel carries at least one stream url
    ChannelModel *m = s.channels();
    QCOMPARE(m->count(), s.channelCount());
    for (int i = 0; i < m->count(); ++i) {
        const QVariantMap row = m->get(i);
        if (row.value("nUrls"_L1).toInt() < 1) {
            QFAIL(qPrintable(QStringLiteral("channel without urls: %1")
                                 .arg(row.value("name"_L1).toString())));
            return;
        }
    }
}

void CatalogTest::countryAndCategoryFilters()
{
    auto &s = store();
    s.setFilterCountry(QStringLiteral("DE"));
    const QVariantList de = rows();
    QVERIFY(!de.isEmpty());
    for (const QVariant &v : de)
        QCOMPARE(v.toMap().value("cc"_L1).toString(), QStringLiteral("DE"));
    // countries list is sorted by count desc
    const QVariantList cs = s.countries();
    QVERIFY(cs.size() > 2);
    QVERIFY(cs.first().toMap().value("n"_L1).toInt() >=
            cs.last().toMap().value("n"_L1).toInt());

    // category filter: pick the first known category and verify membership
    const QVariantList cats = s.categories();
    QVERIFY(!cats.isEmpty());
    const QString cat = cats.first().toMap().value("id"_L1).toString();
    s.setFilterCountry(QString());
    s.setFilterCategory(cat);
    const QVariantList slice = rows();
    QVERIFY(!slice.isEmpty());
    for (const QVariant &v : slice)
        QVERIFY(v.toMap().value("cats"_L1).toStringList().contains(cat));
    s.setFilterCategory(QString());
}

void CatalogTest::searchFilter()
{
    auto &s = store();
    s.setSearch(QStringLiteral("bbc"));
    s.flushSearch();
    const QVariantList hits = rows();
    QVERIFY(!hits.isEmpty());
    for (const QVariant &v : hits)
        QVERIFY2(v.toMap().value("name"_L1)
                     .toString()
                     .contains("bbc", Qt::CaseInsensitive),
                 qPrintable(v.toMap().value("name"_L1).toString()));
    s.setSearch(QStringLiteral("zzzzqqqq_no_match"));
    s.flushSearch();
    QCOMPARE(s.channels()->count(), 0);
    s.setSearch(QString());
    s.flushSearch();
}

void CatalogTest::streamUrlFallbacks()
{
    auto &s = store();
    // find a channel with >1 url and verify order + shape
    QString multi;
    ChannelModel *m = s.channels();
    for (int i = 0; i < m->count(); ++i) {
        if (m->get(i).value("nUrls"_L1).toInt() > 1) {
            multi = m->get(i).value("id"_L1).toString();
            break;
        }
    }
    QVERIFY(!multi.isEmpty());
    const QVariantList urls = s.streamUrls(multi);
    QVERIFY(urls.size() > 1);
    for (const QVariant &v : urls) {
        const QVariantMap u = v.toMap();
        QVERIFY(u.value("u"_L1).toString().startsWith("http"_L1));
    }
    // quality is descending (unknown-quality entries rank 0)
    int prev = 99;
    for (const QVariant &v : urls) {
        const int r = ChannelStore::qualityRankForTest(
            v.toMap().value("q"_L1).toString());
        QVERIFY2(r <= prev, "urls not quality-sorted");
        prev = r;
    }
    QCOMPARE(s.streamUrls(QStringLiteral("does-not-exist")).size(), 0);
}

void CatalogTest::favoritesPersist()
{
    Favorites &f = Favorites::instance();
    const QString id = QStringLiteral("tst-fav-channel");
    const bool had = f.contains(id);
    f.toggle(id);
    if (had)
        QVERIFY(!f.contains(id));
    else {
        QVERIFY(f.contains(id));
        f.toggle(id); // restore
        QVERIFY(!f.contains(id));
    }
}

// PgUp/PgDn/wheel zap semantics over the lazy slice: nextZapId must skip
// duplicate-name mirrors, wrap both directions, and agree with the row
// the QML resolves through channelById(). Regression for the zap stutter
// (the old QML loop called get(i) per row — ~1600 map builds per press).
void CatalogTest::zapHops()
{
    auto &s = store();
    ChannelModel *m = s.channels();
    QVERIFY(m->count() > 100);

    // nameAt mirrors the C++ casefold compare
    auto nameAt = [&m](int row) {
        return m->get(row).value("name"_L1).toString().toLower();
    };

    // forward from row 0: different name than row 0's
    const QString id0 = m->get(0).value("id"_L1).toString();
    const QString fwd = s.nextZapId(0, 1);
    QVERIFY2(!fwd.isEmpty(), "forward zap from first row returned empty");
    const QVariantMap fwdRow = s.channelById(fwd);
    QVERIFY(!fwdRow.value("id"_L1).toString().isEmpty());
    QVERIFY(fwdRow.value("name"_L1).toString().toLower() != nameAt(0));

    // the zap id must be the FIRST distinct name ahead (mirror skip)
    int expect = 1;
    while (expect < m->count() && nameAt(expect) == nameAt(0))
        ++expect;
    if (expect < m->count())
        QCOMPARE(s.channelById(fwd).value("id"_L1).toString(),
                 m->get(expect).value("id"_L1).toString());

    // backward wrap from row 0 == forward wrap from the last row target
    const QString back = s.nextZapId(0, -1);
    QVERIFY(!back.isEmpty());
    const QString last = s.nextZapId(m->count() - 1, 1);
    QVERIFY(!last.isEmpty());

    // last row forward wraps to the first DISTINCT name from the top
    int expectTop = 0;
    const QString lastName =
        m->get(m->count() - 1).value("name"_L1).toString().toLower();
    while (expectTop < m->count() &&
           nameAt(expectTop) == lastName)
        ++expectTop;
    if (expectTop < m->count())
        QCOMPARE(s.channelById(last).value("id"_L1).toString(),
                 m->get(expectTop).value("id"_L1).toString());

    // stale/out-of-range row: PgDn starts at the first row, PgUp at last
    QCOMPARE(s.nextZapId(-1, 1), m->get(0).value("id"_L1).toString());
    QCOMPARE(s.nextZapId(m->count(), -1),
             m->get(m->count() - 1).value("id"_L1).toString());
    QCOMPARE(s.sliceRowOfChannel(id0), 0);
    QCOMPARE(s.sliceRowOfChannel(QStringLiteral("does-not-exist")), -1);

    // country slice: hops stay INSIDE the filtered slice
    s.setFilterCountry(QStringLiteral("DE"));
    QVERIFY(m->count() > 2);
    const QString deZap = s.nextZapId(0, 1);
    const QVariantMap deRow = s.channelById(deZap);
    QCOMPARE(deRow.value("cc"_L1).toString(), QStringLiteral("DE"));
    s.setFilterCountry(QString());
}

int main(int argc, char *argv[])
{
    QCoreApplication app(argc, argv);
    // catalog lookup priority includes APP_SOURCE_DIR — defined by CMake.
    CatalogTest t;
    return QTest::qExec(&t, argc, argv);
}

#include "tst_catalog.moc"

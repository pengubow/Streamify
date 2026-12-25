import Foundation
import Testing
@testable import StreamifyCore

@Suite struct ModelTests {
    @Test func refKeys() {
        #expect(MediaRef(titleId: "tmdb_movie_5").key == "tmdb_movie_5")
        #expect(MediaRef(titleId: "tmdb_tv_5", season: 2, episode: 4).key == "tmdb_tv_5/s2e4")
        #expect(MediaRef(titleId: "x", season: 0, episode: 1).episodeLabel == "S0 E1")
    }

    @Test func titleIds() {
        #expect(TitleID.parse("tmdb_tv_1396")?.tmdbId == 1396)
        #expect(TitleID.parse("tmdb_movie_27205")?.kind == .movie)
        #expect(TitleID.parse("big-buck-bunny-src") == nil)
    }

    @Test func artwork() {
        let content = URL(fileURLWithPath: "/c")
        #expect(Artwork.shortened("https://image.tmdb.org/t/p/w780/abc.jpg") == "/abc.jpg")
        #expect(Artwork.shortened("https://example.com/a.jpg") == "https://example.com/a.jpg")
        #expect(Artwork.url(for: "/abc.jpg", size: .poster, contentDirectory: content)?.absoluteString == "https://image.tmdb.org/t/p/w342/abc.jpg")
        #expect(Artwork.url(for: "show/thumbnail.jpg", size: .poster, contentDirectory: content)?.path == "/c/show/thumbnail.jpg")
        #expect(Artwork.url(for: nil, size: .poster, contentDirectory: content) == nil)
    }

    @Test func sameFile() {
        let a = StreamIdentity(infoHash: "ABC", fileIndex: 1, fileName: "x.mkv")
        #expect(a.isSameFile(as: StreamIdentity(infoHash: "abc", fileIndex: 1)))
        #expect(!a.isSameFile(as: StreamIdentity(infoHash: "abc", fileIndex: 2)))
        #expect(a.isSameFile(as: StreamIdentity(fileName: "x.mkv")))
        #expect(!StreamIdentity(quality: "1080p").isSameFile(as: StreamIdentity(quality: "1080p")))
    }
}

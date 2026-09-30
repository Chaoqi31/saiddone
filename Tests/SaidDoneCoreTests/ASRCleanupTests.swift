import Foundation
import Testing
@testable import SaidDoneCore

struct ASRCleanupTests {
    @Test func stripsTrailingHallucination() {
        #expect((ASRCleanup.strip("帮我修个bug 谢谢大家")) == "帮我修个bug")
    }
    @Test func stripsTraditionalHallucination() {
        #expect((ASRCleanup.strip("跑通这个测试 謝謝大家觀看")) == "跑通这个测试")
    }
    @Test func stripsSubscribeSpam() {
        #expect((ASRCleanup.strip("内容 请不吝点赞订阅转发打赏")) == "内容")
    }
    @Test func keepsNormalText() {
        #expect((ASRCleanup.strip("正常的一句话")) == "正常的一句话")
    }
    @Test func stripsBareTrailingThanks() {
        #expect((ASRCleanup.strip("今天我们来聊聊这个功能。谢谢")) == "今天我们来聊聊这个功能")
        #expect((ASRCleanup.strip("Let's ship it. Thank you.")) == "Let's ship it")
        #expect((ASRCleanup.strip("内容内容 谢谢你")) == "内容内容")
    }
    @Test func keepsThanksInsideSentence() {
        #expect((ASRCleanup.strip("谢谢你帮我看这个问题")) == "谢谢你帮我看这个问题")
    }
}

struct ASRCleanupPropertyTests {
    @Test(arguments: Array(0..<40))
    func strippingIsIdempotent(seed: UInt64) {
        var state = seed &+ 0x9E3779B97F4A7C15
        func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
        let fragments = ["嗯那个", "我觉得", "那个", "hello", "world", "，", "。", " ", "谢谢大家", "订阅",
                         "请订阅频道", "感谢观看", "amazing", "视频", "結尾", "字幕 by", "3:2:1", "\n", "比如"]
        for _ in 0..<200 {
            let text = (0..<(Int(next() % 12) + 1)).map { _ in fragments[Int(next() % UInt64(fragments.count))] }
                .joined()
            let once = ASRCleanup.strip(text)
            let twice = ASRCleanup.strip(once)
            if once != twice {
                #expect(Bool(false), "seed \(seed): \"\(text)\" → \"\(once)\" → \"\(twice)\"")
                return
            }
        }
        #expect(Bool(true))
    }
}

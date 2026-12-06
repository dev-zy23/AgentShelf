import Foundation

enum VideoPreviewSeek {
    enum Outcome:Sendable,Equatable {case completed(Bool),cancelled,timedOut}
    @MainActor static func wait(timeout:Duration = .seconds(10),start:(@escaping @Sendable (Bool)->Void)->Void,
                               cancel:@escaping @Sendable ()->Void)async->Outcome {
        let operation=Operation(cancel:cancel)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if operation.begin(continuation) {
                    start{operation.finish(.completed($0))}
                    operation.arm(timeout)
                }
            }
        } onCancel:{operation.finish(.cancelled,stop:true)}
    }
    private final class Operation:@unchecked Sendable {
        private let lock=NSLock()
        private let cancel:@Sendable ()->Void
        private var result:Outcome?
        private var continuation:CheckedContinuation<Outcome,Never>?
        private var timer:Task<Void,Never>?
        init(cancel:@escaping @Sendable ()->Void){self.cancel=cancel}
        func begin(_ continuation:CheckedContinuation<Outcome,Never>)->Bool {
            lock.lock()
            if let result {lock.unlock();continuation.resume(returning:result);return false}
            self.continuation=continuation;lock.unlock();return true
        }
        func arm(_ delay:Duration) {
            lock.lock();defer{lock.unlock()}
            guard result==nil else{return}
            timer=Task.detached { [weak self] in
                do{try await Task.sleep(for:delay)}catch{return}
                self?.finish(.timedOut,stop:true)
            }
        }
        func finish(_ value:Outcome,stop:Bool=false) {
            lock.lock()
            guard result==nil else{lock.unlock();return}
            result=value;let continuation=continuation;self.continuation=nil
            let timer=timer;self.timer=nil;lock.unlock()
            timer?.cancel()
            continuation?.resume(returning:value)
            if stop {cancel()}
        }
    }
}

// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit

/// Only synchronous receipt IO holds this lock. Callers perform their async
/// operation between reserve/replay and complete/fail, never inside a lock.
struct AgentMutationJournal:Sendable {
    let directory:URL
    init(directory:URL){self.directory=directory.standardizedFileURL}
    struct Claim:Sendable {
        fileprivate let file:URL?
        fileprivate let digest:String
        fileprivate let stored:Record?
    }
    fileprivate struct Record:Codable,Sendable {
        let digest:String
        var state:String
        var result:MediaJSON?
        var failure:AgentFailure?
    }
    func reserve(tool:String,arguments:MediaJSON,key:String?,fileDigest:String?=nil)throws->Claim {
        guard let key else{return Claim(file:nil,digest:"",stored:nil)}
        guard !key.isEmpty,key.utf8.count<=200,!key.contains("\0") else{throw AgentServiceError.invalidArguments("幂等键需要为 1–200 字节的非空字符串。")}
        let digest=Self.hash(try MediaFiles.encode(MediaJSON.object(["tool":.string(tool),"arguments":arguments,"file_sha256":fileDigest.map{.string($0)} ?? .null])))
        let file=directory.appendingPathComponent(Self.hash(Data(key.utf8))+".json")
        return try MediaFiles.withLock(directory:directory) {
            do {
                let record=try JSONDecoder().decode(Record.self,from:MediaFiles.read(file))
                guard record.digest==digest else{throw AgentServiceError.idempotencyConflict}
                guard ["completed","failed"].contains(record.state) else{throw AgentServiceError.operationInProgress}
                return Claim(file:file,digest:digest,stored:record)
            } catch MediaError.notFound {
                try MediaFiles.atomicWrite(MediaFiles.encode(Record(digest:digest,state:"pending")),to:file)
                return Claim(file:file,digest:digest,stored:nil)
            }
        }
    }
    func replay(_ claim:Claim)throws->MediaJSON? {
        guard let record=claim.stored else{return nil}
        if let failure=record.failure{throw failure}
        guard record.state=="completed",let result=record.result else{throw AgentServiceError.operationInProgress}
        return result
    }
    func complete(_ claim:Claim,result:MediaJSON)throws {try write(claim,state:"completed",result:result,failure:nil)}
    func fail(_ claim:Claim,error:Error)throws {
        let failure=AgentFailure(error)
        try write(claim,state:"failed",result:failure.result,failure:failure)
    }
    private func write(_ claim:Claim,state:String,result:MediaJSON?,failure:AgentFailure?)throws {
        guard let file=claim.file else{return}
        try MediaFiles.withLock(directory:directory) {
            let current=try JSONDecoder().decode(Record.self,from:MediaFiles.read(file))
            guard current.digest==claim.digest,current.state=="pending" else{throw AgentServiceError.operationInProgress}
            try MediaFiles.atomicWrite(MediaFiles.encode(Record(digest:claim.digest,state:state,result:result,failure:failure)),to:file)
        }
    }
    static func hash(_ data:Data)->String {SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()}
}

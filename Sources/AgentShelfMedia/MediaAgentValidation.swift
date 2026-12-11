// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import AVFoundation

/// Validate either a stored document or a full candidate before a CAS. The
/// caller pins revisions and verifies the creative-to-document relationship.
enum MediaAgentValidation {
    static func validateImage(_ document:MediaProject,assetID:String,project:CreativeProject,library:MediaLibrary)async throws->ImageRecipe {
        try validateMetadata(document,kind:.image)
        guard document.assetIDs == [assetID],project.assetIDs.contains(assetID),
              let asset=try await library.listAssets().first(where:{$0.id==assetID}),asset.kind == .image else {
            throw AgentServiceError.invalidArguments("图片配方必须与当前创作项目的这一份图片原件准确对应。")
        }
        _ = try await library.assetURL(id:assetID)
        let recipe=try document.decodeRecipe(ImageRecipe.self);try recipe.validate()
        guard try MediaJSON(recipe)==document.recipe else{throw AgentServiceError.invalidArguments("图片配方含未知字段，请读取完整配方后修改。")}
        return recipe
    }
    static func validateVideo(_ document:MediaProject,project:CreativeProject,library:MediaLibrary)async throws->VideoRecipe {
        try validateMetadata(document,kind:.video)
        let recipe=try document.decodeRecipe(VideoRecipe.self);try recipe.validate()
        guard try MediaJSON(recipe)==document.recipe,Set(document.assetIDs)==Set(recipe.assetIDs),document.assetIDs.count==Set(document.assetIDs).count,
              Set(recipe.assetIDs).isSubset(of:Set(project.assetIDs)) else {
            throw AgentServiceError.invalidArguments("视频配方含未知字段、不一致的原件引用，或使用了创作项目之外的素材。")
        }
        try await validateVideoSources(recipe,library:library,allowedAssetIDs:project.assetIDs)
        return recipe
    }
    static func validateVideoSources(_ recipe:VideoRecipe,library:MediaLibrary,allowedAssetIDs:[String]?=nil)async throws {
        try recipe.validate()
        if let allowedAssetIDs, !Set(recipe.assetIDs).isSubset(of:Set(allowedAssetIDs)) {
            throw AgentServiceError.invalidArguments("视频配方使用了创作项目之外的原件。")
        }
        let all=try await library.listAssets(),byID=Dictionary(uniqueKeysWithValues:all.map{($0.id,$0)})
        func source(_ id:String)throws->MediaAsset {
            guard let asset=byID[id] else{throw VideoRenderError.missingAsset(id)};return asset
        }
        func duration(_ asset:MediaAsset,start:Double,end:Double?)throws->Double {
            guard let available=asset.duration,available.isFinite,available>0,start<available,(end ?? available)<=available+0.001 else {
                throw AgentServiceError.invalidArguments("视频配方的截取范围超过原件真实时长。")
            }
            return (end ?? available)-start
        }
        var total=0.0
        for clip in recipe.clips {
            try Task.checkCancellation()
            let asset=try source(clip.assetID)
            let expected:MediaKind = clip.resolvedSourceKind == .image ? .image:.video
            guard asset.kind == expected else{throw AgentServiceError.invalidArguments("画面片段 sourceKind 必须与图片或视频原件真实类型一致。")}
            _ = try await library.assetURL(id:asset.id)
            if expected == .image {
                guard let end=clip.trimEnd else{throw AgentServiceError.invalidArguments("图片片段必须通过 trimEnd 指定展示时长。")}
                total += (end-clip.trimStart)/clip.speed
            } else {total += try duration(asset,start:clip.trimStart,end:clip.trimEnd)/clip.speed}
        }
        guard total.isFinite,total>0,total<=86_400 else{throw VideoRenderError.invalidRecipe("时间线超过可处理范围。")}
        for clip in recipe.audioClips {
            try Task.checkCancellation()
            let asset=try source(clip.assetID)
            guard asset.kind == .audio || asset.kind == .video,clip.start<total else{throw AgentServiceError.invalidArguments("独立音轨必须引用带声音的音视频原件，且起点位于时间线内。")}
            _ = try duration(asset,start:clip.trimStart,end:clip.trimEnd)
            let url=try await library.assetURL(id:asset.id)
            guard !(try await AVURLAsset(url:url).loadTracks(withMediaType:.audio)).isEmpty else {
                throw AgentServiceError.invalidArguments("独立音轨引用的原件没有可读取的声音轨道。")
            }
        }
    }
    static func validateMetadata(_ document:MediaProject,kind:MediaKind)throws {
        try MediaFiles.validateID(document.id)
        guard document.kind==kind,document.revision>0,document.revision<Int.max,
              !document.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,document.title.utf8.count<=1024,!document.title.contains("\0"),
              document.createdAt.timeIntervalSince1970.isFinite,document.updatedAt.timeIntervalSince1970.isFinite else {
            throw AgentServiceError.invalidArguments("目标必须是有效的媒体配方项目。")
        }
    }
}

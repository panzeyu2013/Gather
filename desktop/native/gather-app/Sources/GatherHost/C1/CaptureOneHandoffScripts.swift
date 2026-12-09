// Capture One handoff scripts. A preview and its mutations address the same document and collection by ID.
import Foundation
import GatherProtocol
import GatherUI

extension CaptureOneBridge {
    static func handoffDocumentsScript(appName: String) -> String {
        """
        \(escapedFieldHandler)
        \(handoffPathHandler)
        tell application "\(appName)"
          set gaOutput to "DOCUMENTS" & linefeed
          repeat with gaDocument in documents
            set gaID to id of gaDocument as text
            set gaPath to my handoffPath(path of gaDocument)
            set gaName to name of gaDocument as text
            set gaOutput to gaOutput & my escapeField(gaID) & tab & my escapeField(gaName) & tab & my escapeField(gaPath) & linefeed
          end repeat
          return gaOutput & "END"
        end tell
        """
    }

    static func handoffPreviewScript(appName: String, document: CaptureOneHandoffDocument, paths: [String]) -> String {
        let requested = paths.map(handoffPathCandidates).joined(separator: ", ")
        return """
        \(escapedFieldHandler)
        \(handoffPathHandler)
        tell application "\(appName)"
        \(handoffDocumentGuard(document))
          set gaOutput to "PREVIEW" & tab & my escapeField(gaCollectionID) & tab & my escapeField(name of gaCollection as text) & linefeed
          set gaIndex to 0
          repeat with gaRequested in {\(requested)}
            set gaIndex to gaIndex + 1
            set gaImages to {}
            considering case
              repeat with gaCandidate in gaRequested
                set gaPath to contents of gaCandidate
                set gaImages to every image of gaDocument whose path is gaPath
                if (count of gaImages) > 0 then exit repeat
              end repeat
            end considering
            repeat with gaImage in gaImages
              set gaImagePath to path of gaImage as text
              repeat with gaVariant in (variants of gaImage)
                set gaPicked to "0"
                if pick of gaVariant then set gaPicked to "1"
                set gaOutput to gaOutput & gaIndex & tab & my escapeField(id of gaVariant as text) & tab & my escapeField(gaImagePath) & tab & (position of gaVariant as text) & tab & (rating of gaVariant as text) & tab & (color tag of gaVariant as text) & tab & gaPicked & linefeed
              end repeat
            end repeat
          end repeat
          if (id of current collection of gaDocument as text) is not gaCollectionID then return "ERROR" & tab & "collection"
          return gaOutput & "END"
        end tell
        """
    }

    static func handoffMutationScript(
        appName: String,
        document: CaptureOneHandoffDocument,
        collectionID: String,
        targets: [CaptureOneHandoffTarget],
        action: CaptureOneHandoffAction
    ) -> String {
        let rows = targets.map { target in
            let photo = target.photo
            let variant = target.variant
            let rating = min(5, max(0, photo.rating))
            let colorTag = C1ColorTagMapping.label(for: photo.colorTag) == nil ? 0 : photo.colorTag
            return """
            {\(handoffLiteral(variant.path)), \(handoffLiteral(variant.id)), \(rating), \(colorTag), \(photo.pick == true), \(variant.rating), \(variant.colorTag), \(variant.picked), \(variant.position)}
            """
        }.joined(separator: ", ")
        let apply: String
        switch action {
        case .writeJudgements:
            apply = handoffWriteJudgements
        case .createAlbum(let name):
            apply = handoffAlbum(name: name)
        }
        return """
        \(escapedFieldHandler)
        \(handoffPathHandler)
        tell application "\(appName)"
        \(handoffDocumentGuard(document))
          if gaCollectionID is not \(handoffLiteral(collectionID)) then return "ERROR" & tab & "collection"
          set gaRows to {\(rows)}
          set gaTargets to {}
          repeat with gaRow in gaRows
            set gaPath to item 1 of gaRow
            set gaVariantID to item 2 of gaRow
            set gaMatches to {}
            considering case
              set gaImages to every image of gaDocument whose path is gaPath
              repeat with gaImage in gaImages
                if (path of gaImage as text) is gaPath then
                  repeat with gaVariant in (variants of gaImage)
                    if (id of gaVariant as text) is gaVariantID then set end of gaMatches to contents of gaVariant
                  end repeat
                end if
              end repeat
            end considering
            if (count of gaMatches) is not 1 then return "ERROR" & tab & "variant"
            set end of gaTargets to item 1 of gaMatches
          end repeat
          if (id of current collection of gaDocument as text) is not gaCollectionID then return "ERROR" & tab & "collection"
        \(apply)
        end tell
        """
    }

    // The document ID is scoped to Capture One. Rechecking its path also prevents a stale
    // binding from addressing a copy of the document with the same internal identifier.
    private static func handoffDocumentGuard(_ document: CaptureOneHandoffDocument) -> String {
        """
          set gaDocumentID to \(handoffLiteral(document.scriptID))
          set gaDocumentPath to \(handoffLiteral(document.path))
          considering case
            set gaDocuments to {}
            repeat with gaCandidate in (every document whose id is gaDocumentID)
              if (id of gaCandidate as text) is gaDocumentID and (my handoffPath(path of gaCandidate)) is gaDocumentPath then
                set end of gaDocuments to contents of gaCandidate
              end if
            end repeat
            if (count of gaDocuments) is not 1 then return "ERROR" & tab & "document"
            set gaDocument to item 1 of gaDocuments
          end considering
          set gaCollection to current collection of gaDocument
          if gaCollection is missing value then return "ERROR" & tab & "collection"
          set gaCollectionID to id of gaCollection as text
          if gaCollectionID is "" then return "ERROR" & tab & "collection"
        """
    }

    private static let handoffPathHandler = """
    on handoffPath(gaValue)
      if gaValue is missing value then return ""
      if class of gaValue is text then return gaValue
      return POSIX path of gaValue
    end handoffPath
    """

    private static func handoffPathCandidates(_ path: String) -> String {
        let canonical = ScanPath.canonical(path)
        var paths = canonical == path ? [path] : [path, canonical]
        if canonical.hasPrefix("/tmp/") || canonical.hasPrefix("/var/") {
            let alias = "/private" + canonical
            if !paths.contains(alias) { paths.append(alias) }
        }
        return "{\(paths.map(handoffLiteral).joined(separator: ", "))}"
    }

    // Reuse the common literal escaping. Encode line breaks as expressions so filenames
    // containing them remain addressable without interpolating literal script lines.
    private static func handoffLiteral(_ value: String) -> String {
        let segments = value.components(separatedBy: "\r").map { segment in
            segment.components(separatedBy: "\n").map(appleScriptLiteral).joined(separator: " & linefeed & ")
        }
        return "(" + segments.joined(separator: " & return & ") + ")"
    }

    private static let handoffStaleJudgement = "rating of gaTarget is not (item 6 of gaRow) or color tag of gaTarget is not (item 7 of gaRow) or pick of gaTarget is not (item 8 of gaRow)"

    private static let handoffWriteJudgements = """
      repeat with gaIndex from 1 to count of gaTargets
        set gaTarget to item gaIndex of gaTargets
        set gaRow to item gaIndex of gaRows
        if \(handoffStaleJudgement) then return "ERROR" & tab & "judgement"
      end repeat
      set gaOutput to "WRITTEN" & linefeed
      repeat with gaIndex from 1 to count of gaTargets
        set gaTarget to item gaIndex of gaTargets
        set gaRow to item gaIndex of gaRows
        set gaVerified to "0"
        try
          considering case
            if (id of gaTarget as text) is not (item 2 of gaRow) or (path of parent image of gaTarget as text) is not (item 1 of gaRow) then error "variant changed"
          end considering
          if \(handoffStaleJudgement) then error "judgement changed"
          set rating of gaTarget to item 3 of gaRow
          set color tag of gaTarget to item 4 of gaRow
          if item 5 of gaRow then set pick of gaTarget to true
          if rating of gaTarget is (item 3 of gaRow) and color tag of gaTarget is (item 4 of gaRow) and (not (item 5 of gaRow) or pick of gaTarget) then set gaVerified to "1"
        end try
        set gaOutput to gaOutput & gaVerified & linefeed
      end repeat
      return gaOutput & "END"
    """

    // Album membership can expand a primary variant to its full group. Verify the exact
    // selection in the album without removing or changing any of the sibling variants.
    // A new session album can also reassign the IDs. For that album alone, the added
    // group's position and judgements distinguish siblings from the submitted variants.
    private static func handoffAlbum(name: String) -> String {
        """
          set gaAlbumName to \(handoffLiteral(name))
          set gaExisting to every collection of gaDocument whose name is gaAlbumName
          set gaCreated to (count of gaExisting) is 0
          if gaCreated then
            repeat with gaIndex from 1 to count of gaTargets
              set gaTarget to item gaIndex of gaTargets
              set gaRow to item gaIndex of gaRows
              if (position of gaTarget is not (item 9 of gaRow)) or \(handoffStaleJudgement) then return "ERROR" & tab & "judgement"
            end repeat
            set gaAlbum to make new collection at end of collections of gaDocument with properties {name:gaAlbumName, kind:album}
            try
              add inside gaAlbum variants gaTargets
            end try
          else
            if (count of gaExisting) is not 1 then return "ERROR" & tab & "album"
            set gaAlbum to item 1 of gaExisting
            if kind of gaAlbum is not album then return "ERROR" & tab & "album"
          end if
          set gaKeys to {}
          set gaPaths to {}
          repeat with gaRow in gaRows
            set gaPath to item 1 of gaRow
            set end of gaPaths to gaPath
            set gaKey to my escapeField(gaPath) & tab
            if gaCreated then
              set gaKey to gaKey & (item 9 of gaRow as text) & tab & (item 6 of gaRow as text) & tab & (item 7 of gaRow as text) & tab & (item 8 of gaRow as text)
            else
              set gaKey to gaKey & my escapeField(item 2 of gaRow)
            end if
            set end of gaKeys to gaKey
          end repeat
          set gaAlbumTargets to {}
          set gaMatchedKeys to {}
          set gaCompanions to 0
          set gaUnrelated to false
          considering case
            repeat with gaMember in (variants of gaAlbum)
              set gaPath to path of parent image of gaMember as text
              set gaKey to my escapeField(gaPath) & tab
              if gaCreated then
                set gaKey to gaKey & (position of gaMember as text) & tab & (rating of gaMember as text) & tab & (color tag of gaMember as text) & tab & (pick of gaMember as text)
              else
                set gaKey to gaKey & my escapeField(id of gaMember as text)
              end if
              if gaKeys contains gaKey and gaMatchedKeys does not contain gaKey then
                set end of gaAlbumTargets to contents of gaMember
                set end of gaMatchedKeys to gaKey
              else if gaPaths contains gaPath then
                set gaCompanions to gaCompanions + 1
              else
                set gaUnrelated to true
              end if
            end repeat
          end considering
          set gaMatched to count of gaMatchedKeys
          set gaComplete to gaMatched is (count of gaKeys) and not gaUnrelated
          if not gaCreated and gaUnrelated then return "ERROR" & tab & "album"
          if not gaCreated and not gaComplete then return "ERROR" & tab & "albumVariants"
          set gaConfirmed to false
          if gaComplete then
            try
              set current document to gaDocument
              set current collection of gaDocument to gaAlbum
              set gaAlbumID to id of gaAlbum as text
              if (id of current collection of gaDocument as text) is not gaAlbumID then error "album changed"
              set gaSelected to every variant of gaAlbum whose selected is true
              if (count of gaSelected) > 0 then deselect gaDocument variants gaSelected
              select gaDocument variants gaAlbumTargets
              set gaConfirmed to ((id of current collection of gaDocument as text) is gaAlbumID) and ((count of (every variant of gaAlbum whose selected is true)) is gaMatched)
              repeat with gaMember in gaAlbumTargets
                if not (selected of gaMember) then set gaConfirmed to false
              end repeat
            on error
              set gaConfirmed to false
            end try
          end if
          return "ALBUM" & tab & gaMatched & tab & gaCompanions & tab & (gaConfirmed as text)
        """
    }
}

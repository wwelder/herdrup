// Swift 6.1 Linux, from the repo root:
// swift -I /usr/lib/swift/host -L /usr/lib/swift/host scripts/check-app-members.swift \
//   $(git diff --name-only --diff-filter=ACMR "$(git merge-base origin/main HEAD)" -- 'App/*.swift')
// Syntactic check only. Review flagged overloads with identical argument labels.
import Foundation
import SwiftParser
import SwiftSyntax

var seen: [String: String] = [:]
var failed = false
for file in CommandLine.arguments.dropFirst() {
    let tree = Parser.parse(source: try String(contentsOfFile: file, encoding: .utf8))
    let locations = SourceLocationConverter(fileName: file, tree: tree)

    func scanFileScope(_ statements: CodeBlockItemListSyntax) {
        for statement in statements {
            if let decl = statement.item.as(DeclSyntax.self) { scan(decl, in: "") }
        }
    }

    func scan(_ decl: DeclSyntax, in scope: String) {
        func record(_ kind: String, _ name: String) {
            let line = decl.startLocation(converter: locations).line
            let key = scope.isEmpty ? name : "\(scope).\(name)"
            let location = "\(file):\(line)"
            print("\(location) \(kind) \(key)")
            if let prior = seen.updateValue(location, forKey: key) {
                print("Duplicate \(key) at \(prior) and \(location)")
                failed = true
            }
        }
        if let conditional = decl.as(IfConfigDeclSyntax.self) {
            for clause in conditional.clauses {
                if let members = clause.elements?.as(MemberBlockItemListSyntax.self) {
                    for member in members { scan(member.decl, in: scope) }
                } else if let statements = clause.elements?.as(CodeBlockItemListSyntax.self) {
                    scanFileScope(statements)
                }
            }
        } else if let ext = decl.as(ExtensionDeclSyntax.self) {
            for member in ext.memberBlock.members { scan(member.decl, in: ext.extendedType.trimmedDescription) }
        } else if let type = decl.asProtocol(DeclGroupSyntax.self),
                  let named = decl.asProtocol(NamedDeclSyntax.self) {
            let name = named.name.text
            record(type.introducer.text, name)
            for member in type.memberBlock.members {
                scan(member.decl, in: scope.isEmpty ? name : "\(scope).\(name)")
            }
        } else if let variable = decl.as(VariableDeclSyntax.self) {
            for binding in variable.bindings {
                record(variable.bindingSpecifier.text, binding.pattern.trimmedDescription)
            }
        } else if let function = decl.as(FunctionDeclSyntax.self) {
            let labels = function.signature.parameterClause.parameters.map { $0.firstName.text + ":" }.joined()
            record("func", "\(function.name.text)(\(labels))")
        } else if let cases = decl.as(EnumCaseDeclSyntax.self) {
            for element in cases.elements { record("case", element.name.text) }
        }
    }

    scanFileScope(tree.statements)
}
exit(failed ? 1 : 0)

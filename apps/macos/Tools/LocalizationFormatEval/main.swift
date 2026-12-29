import Foundation

// Exercise compiled String Catalog plural rules, without launching Talos or
// changing the user's language, preferences, or conversation history.
let root = CommandLine.arguments.dropFirst().first ?? ""
struct CountLabel {
    let render: (Int, Bundle, Locale) -> String
    let english: (String, String)
    let french: (String, String)
}
let labels: [CountLabel] = [
    .init(render: { String(localized: "\($0) documents", bundle: $1, locale: $2) }, english: ("document", "documents"), french: ("document", "documents")),
    .init(render: { String(localized: "\($0) tasks", bundle: $1, locale: $2) }, english: ("task", "tasks"), french: ("tâche", "tâches")),
    .init(render: { String(localized: "\($0) plugins", bundle: $1, locale: $2) }, english: ("plugin", "plugins"), french: ("extension", "extensions")),
    .init(render: { String(localized: "\($0) attachments kept", bundle: $1, locale: $2) }, english: ("attachment kept", "attachments kept"), french: ("pièce jointe conservée", "pièces jointes conservées")),
    .init(render: { String(localized: "\($0) models available", bundle: $1, locale: $2) }, english: ("model available", "models available"), french: ("modèle disponible", "modèles disponibles")),
    .init(render: { String(localized: "\($0) changed files", bundle: $1, locale: $2) }, english: ("changed file", "changed files"), french: ("fichier modifié", "fichiers modifiés")),
    .init(render: { String(localized: "\($0) errors", bundle: $1, locale: $2) }, english: ("error", "errors"), french: ("erreur", "erreurs")),
    .init(render: { String(localized: "\($0) warnings", bundle: $1, locale: $2) }, english: ("warning", "warnings"), french: ("avertissement", "avertissements")),
]
var checks = 0
for language in ["en", "fr"] {
    guard let bundle = Bundle(path: root + "/" + language + ".lproj") else {
        fatalError("Missing compiled localization: " + language)
    }
    let locale = Locale(identifier: language)
    for (resources, templates) in [(0, 1), (1, 1), (1, 2), (21, 0)] {
        let actual = String(localized: "Resources (\(resources)) · Templates (\(templates))",
                            bundle: bundle, locale: locale)
        let expected = language == "fr"
            ? "Ressources (\(resources)) · Modèles (\(templates))"
            : "Resources (\(resources)) · Templates (\(templates))"
        guard actual == expected else { fatalError("\(language): expected \(expected), got \(actual)") }
        checks += 1
    }
    for label in labels {
        for count in [0, 1, 2, 21] {
            let forms = language == "fr" ? label.french : label.english
            let singular = language == "fr" ? count <= 1 : count == 1
            let expected = "\(count) " + (singular ? forms.0 : forms.1)
            let actual = label.render(count, bundle, locale)
            guard actual == expected else {
                fatalError("\(language): expected \(expected), got \(actual)")
            }
            checks += 1
        }
    }
}
print("PLURAL_FORMAT_CHECKS: \(checks), FAILURES: 0")

import 'dart:async';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_study_card.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';

import 'base_tool.dart';

class StudyCardsTool
    extends RepositoryTool<Map<String, dynamic>, Map<String, dynamic>> {
  StudyCardsTool()
      : super(
          name: 'study_cards',
          description:
              'Render an interactive set of active-recall flashcards and/or multiple-choice self-test questions inside the chat UI (with flip-to-reveal, mastery tracking, Markdown & Anki CSV export). Call this whenever the user asks for flashcards, quizzes, review questions, or self-testing.',
          inputJsonSchema: const {
            'type': 'object',
            'required': ['title', 'cards'],
            'properties': {
              'title': {
                'type': 'string',
                'description':
                    'Required. Deck title (e.g. chapter name or topic).',
              },
              'cards': {
                'type': 'array',
                'description': 'Required. List of 2-12 study cards.',
                'items': {
                  'type': 'object',
                  'required': ['question', 'answer'],
                  'properties': {
                    'question': {
                      'type': 'string',
                      'description': 'Prompt or question shown on card front.',
                    },
                    'answer': {
                      'type': 'string',
                      'description':
                          'Concise authoritative answer/explanation shown on card back.',
                    },
                    'hint': {
                      'type': 'string',
                      'description': 'Optional brief hint.',
                    },
                    'tag': {
                      'type': 'string',
                      'description': 'Optional concept/chapter tag.',
                    },
                    'options': {
                      'type': 'array',
                      'items': {'type': 'string'},
                      'description':
                          'Optional 3-4 answer choices for a multiple-choice quiz card.',
                    },
                    'correctOptionIndex': {
                      'type': 'integer',
                      'description':
                          'Zero-based index of the correct choice in options.',
                    },
                  },
                },
              },
            },
          },
          timeout: const Duration(seconds: 4),
        );

  @override
  Map<String, dynamic> parseInput(Map<String, dynamic> json) => json;

  @override
  Future<Map<String, dynamic>> run(Map<String, dynamic> input) async {
    final deck = AiStudyDeck.fromJson(input);
    if (deck.cards.isEmpty) {
      throw ArgumentError(
        'cards must contain at least one valid item with question and answer',
      );
    }
    return deck.toJson();
  }
}

final AiToolDefinition studyCardsToolDefinition = AiToolDefinition(
  id: 'study_cards',
  agentDescription:
      'Render interactive active-recall flashcards and multiple-choice self-test quizzes with Anki CSV export.',
  displayNameBuilder: (L10n l10n) => l10n.aiToolStudyCardsName,
  descriptionBuilder: (L10n l10n) => l10n.aiToolStudyCardsDescription,
  build: (context) => StudyCardsTool().tool,
);

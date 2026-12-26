Feature: Deploy branch guard

  A production deploy only runs from the default branch. The deploy script
  enforces this itself, so widening the job rules in a consuming project cannot
  deploy a feature branch.

  Scenario: A non-preview deploy on a feature branch is refused
    Given a deploy checkout on branch "feature-x" with default branch "main"
    When I run a non-preview deploy
    Then the deploy is refused with a message naming the branches
    And no deploy tool runs

  Scenario: A preview deploy on a feature branch is allowed
    Given a deploy checkout on branch "feature-x" with default branch "main"
    When I run a preview deploy
    Then the deploy proceeds
    And the app is evaluated

  Scenario: A local deploy on a feature branch with the opt-in is allowed
    Given a deploy checkout on branch "feature-x" with default branch "main"
    When I run a local deploy with the non-default-branch opt-in
    Then the deploy proceeds
    And the app is evaluated

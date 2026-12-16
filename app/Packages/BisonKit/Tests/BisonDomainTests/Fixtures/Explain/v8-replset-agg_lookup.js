{
  explainVersion: "2",
  stages: [
    {
      $cursor: {
        queryPlanner: {
          namespace: "test_249B498365534BDFBEC6.orders",
          parsedQuery: {
            n: {
              $lt: 3
            }
          },
          indexFilterSet: false,
          queryHash: "D6EA13D8",
          planCacheShapeHash: "D6EA13D8",
          planCacheKey: "A040DF53",
          optimizationTimeMillis: 0,
          maxIndexedOrSolutionsReached: false,
          maxIndexedAndSolutionsReached: false,
          maxScansToExplodeReached: false,
          prunedSimilarIndexes: false,
          winningPlan: {
            isCached: false,
            queryPlan: {
              stage: "EQ_LOOKUP",
              planNodeId: 3,
              foreignCollection: "test_249B498365534BDFBEC6.orders",
              localField: "n",
              foreignField: "n",
              asField: "x",
              strategy: "IndexedLoopJoin",
              indexName: "n_1_status_1",
              indexKeyPattern: {
                n: 1,
                status: 1
              },
              scanDirection: "forward",
              inputStage: {
                stage: "FETCH",
                planNodeId: 2,
                inputStage: {
                  stage: "IXSCAN",
                  planNodeId: 1,
                  keyPattern: {
                    n: 1,
                    status: 1
                  },
                  indexName: "n_1_status_1",
                  isMultiKey: false,
                  multiKeyPaths: {
                    n: [],
                    status: []
                  },
                  isUnique: false,
                  isSparse: false,
                  isPartial: false,
                  indexVersion: 2,
                  direction: "forward",
                  indexBounds: {
                    n: [
                      "[-inf.0, 3)"
                    ],
                    status: [
                      "[MinKey, MaxKey]"
                    ]
                  }
                }
              }
            },
            slotBasedPlan: {
              slots: "$$RESULT=s33 env: { s5 = {\"n\" : 1, \"status\" : 1} }",
              stages: "[3] mkobj s33 s6 [] drop [x = s32] true false \n[3] nlj inner [s6] [s13] \n    left \n        [3] nlj inner [s6] [s6] \n            left \n                [2] nlj inner [] [s1, s2, s3, s4, s5] \n                    left \n                        [1] ixseek KS(1F00000000000000000A0104) KS(2B060A0104) s4 s1 s2 s3 [] @\"6c696d60-8afb-4fcf-bfa2-db164b556df3\" @\"n_1_status_1\" true \n                    right \n                        [2] limit 1ll \n                        [2] seek s1 s6 s7 s2 s3 s4 s5 none none [] @\"6c696d60-8afb-4fcf-bfa2-db164b556df3\" true false \n            right \n                [3] project [s13 = \n                    if isArrayEmpty(s11) \n                    then [null] \n                    else s11 \n               ] \n                [3] group [] [s11 = addToSet(s9)] spillSlots[s12] mergingExprs[aggSetUnion(s12)] \n                [3] unwind s9 s10 s8 true \n                [3] project [s8 = getField(s6, \"n\")] \n                [3] limit 1ll \n                [3] coscan \n    right \n        [3] limit 1ll \n        [3] union [s32] \n            branch0 [s30] \n                [3] project [s30 = getElement(s28, 0)] \n                [3] group [] [s28 = addToArrayCapped(s26, 104857600)] spillSlots[s29] mergingExprs[aggConcatArraysCapped(s29, 104857600)] \n                [3] filter {traverseF((getField(s26, \"n\") ?: null), lambda(l1.0) { isMember(l1.0, s13) }, true)} \n                [3] nlj inner [] [s22, s24, s25, s23, s21] \n                    left \n                        [3] nlj inner [s21] [s19, s20] \n                            left \n                                [3] nlj inner [] [s14] \n                                    left \n                                        [3] unwind s14 s15 s13 true \n                                        [3] limit 1ll \n                                        [3] coscan \n                                    right \n                                        [3] project [s19 = ks(1ll, 0, s18, 1ll), s20 = ks(1ll, 0, s18, 2ll), s21 = {\"n\" : 1, \"status\" : 1}] \n                                        [3] union [s18] \n                                            branch0 [s16] \n                                                [3] filter {(isArray(s14) && !(isMember(s16, s13)))} \n                                                [3] project [s16 = (getElement(s14, 0) ?: undefined)] \n                                                [3] limit 1ll \n                                                [3] coscan \n                                            branch1 [s17] \n                                                [3] project [s17 = s14] \n                                                [3] limit 1ll \n                                                [3] coscan \n                            right \n                                [3] ixseek s19 s20 s23 s22 s24 s25 [] @\"6c696d60-8afb-4fcf-bfa2-db164b556df3\" @\"n_1_status_1\" true \n                    right \n                        [3] limit 1ll \n                        [3] seek s22 s26 s27 s24 s25 s23 s21 none none [] @\"6c696d60-8afb-4fcf-bfa2-db164b556df3\" true false \n            branch1 [s31] \n                [3] project [s31 = []] \n                [3] limit 1ll \n                [3] coscan \n"
            }
          },
          rejectedPlans: []
        },
        executionStats: {
          executionSuccess: true,
          nReturned: 3,
          executionTimeMillis: 0,
          totalKeysExamined: 6,
          totalDocsExamined: 6,
          executionStages: {
            stage: "mkobj",
            planNodeId: 3,
            nReturned: 3,
            executionTimeMillisEstimate: 0,
            opens: 1,
            closes: 1,
            saveState: 1,
            restoreState: 1,
            isEOF: 1,
            objSlot: 33,
            rootSlot: 6,
            fieldBehavior: "drop",
            fields: [],
            projectFields: [
              "x"
            ],
            projectSlots: [
              NumberLong("32")
            ],
            forceNewObject: true,
            returnOldObject: false,
            inputStage: {
              stage: "nlj",
              planNodeId: 3,
              nReturned: 3,
              executionTimeMillisEstimate: 0,
              opens: 1,
              closes: 1,
              saveState: 1,
              restoreState: 1,
              isEOF: 1,
              totalDocsExamined: 6,
              totalKeysExamined: 6,
              collectionScans: 0,
              collectionSeeks: 6,
              indexScans: 0,
              indexSeeks: 4,
              indexesUsed: [
                "n_1_status_1",
                "n_1_status_1"
              ],
              innerOpens: 3,
              innerCloses: 1,
              outerProjects: [
                NumberLong("6")
              ],
              outerCorrelated: [
                NumberLong("13")
              ],
              outerStage: {
                stage: "nlj",
                planNodeId: 3,
                nReturned: 3,
                executionTimeMillisEstimate: 0,
                opens: 1,
                closes: 1,
                saveState: 1,
                restoreState: 1,
                isEOF: 1,
                totalDocsExamined: 3,
                totalKeysExamined: 3,
                collectionScans: 0,
                collectionSeeks: 3,
                indexScans: 0,
                indexSeeks: 1,
                indexesUsed: [
                  "n_1_status_1"
                ],
                innerOpens: 3,
                innerCloses: 1,
                outerProjects: [
                  NumberLong("6")
                ],
                outerCorrelated: [
                  NumberLong("6")
                ],
                outerStage: {
                  stage: "nlj",
                  planNodeId: 2,
                  nReturned: 3,
                  executionTimeMillisEstimate: 0,
                  opens: 1,
                  closes: 1,
                  saveState: 1,
                  restoreState: 1,
                  isEOF: 1,
                  totalDocsExamined: 3,
                  totalKeysExamined: 3,
                  collectionScans: 0,
                  collectionSeeks: 3,
                  indexScans: 0,
                  indexSeeks: 1,
                  indexesUsed: [
                    "n_1_status_1"
                  ],
                  innerOpens: 3,
                  innerCloses: 1,
                  outerProjects: [],
                  outerCorrelated: [
                    NumberLong("1"),
                    NumberLong("2"),
                    NumberLong("3"),
                    NumberLong("4"),
                    NumberLong("5")
                  ],
                  outerStage: {
                    stage: "ixseek",
                    planNodeId: 1,
                    nReturned: 3,
                    executionTimeMillisEstimate: 0,
                    opens: 1,
                    closes: 1,
                    saveState: 1,
                    restoreState: 1,
                    isEOF: 1,
                    indexName: "n_1_status_1",
                    keysExamined: 3,
                    seeks: 1,
                    numReads: 4,
                    indexKeySlot: 4,
                    recordIdSlot: 1,
                    snapshotIdSlot: 2,
                    indexIdentSlot: 3,
                    outputSlots: [],
                    indexKeysToInclude: "00000000000000000000000000000000",
                    seekKeyLow: "KS(1F00000000000000000A0104) ",
                    seekKeyHigh: "KS(2B060A0104) "
                  },
                  innerStage: {
                    stage: "limit",
                    planNodeId: 2,
                    nReturned: 3,
                    executionTimeMillisEstimate: 0,
                    opens: 3,
                    closes: 1,
                    saveState: 1,
                    restoreState: 1,
                    isEOF: 1,
                    limit: 1,
                    inputStage: {
                      stage: "seek",
                      planNodeId: 2,
                      nReturned: 3,
                      executionTimeMillisEstimate: 0,
                      opens: 3,
                      closes: 1,
                      saveState: 1,
                      restoreState: 1,
                      isEOF: 0,
                      numReads: 3,
                      recordSlot: 6,
                      recordIdSlot: 7,
                      seekRecordIdSlot: 1,
                      snapshotIdSlot: 2,
                      indexIdentSlot: 3,
                      indexKeySlot: 4,
                      indexKeyPatternSlot: 5,
                      scanFieldNames: [],
                      scanFieldSlots: []
                    }
                  }
                },
                innerStage: {
                  stage: "project",
                  planNodeId: 3,
                  nReturned: 3,
                  executionTimeMillisEstimate: 0,
                  opens: 3,
                  closes: 1,
                  saveState: 1,
                  restoreState: 1,
                  isEOF: 1,
                  projections: {
                    "13": "\n    if isArrayEmpty(s11) \n    then [null] \n    else s11 \n"
                  },
                  inputStage: {
                    stage: "group",
                    planNodeId: 3,
                    nReturned: 3,
                    executionTimeMillisEstimate: 0,
                    opens: 3,
                    closes: 1,
                    saveState: 1,
                    restoreState: 1,
                    isEOF: 1,
                    groupBySlots: [],
                    expressions: {
                      "11": "addToSet(s9) ",
                      initExprs: {
                        "11": null
                      }
                    },
                    mergingExprs: {
                      "12": "aggSetUnion(s12) "
                    },
                    usedDisk: false,
                    spills: 0,
                    spilledBytes: 0,
                    spilledRecords: 0,
                    spilledDataStorageSize: 0,
                    inputStage: {
                      stage: "unwind",
                      planNodeId: 3,
                      nReturned: 3,
                      executionTimeMillisEstimate: 0,
                      opens: 3,
                      closes: 3,
                      saveState: 1,
                      restoreState: 1,
                      isEOF: 1,
                      inputSlot: 8,
                      outSlot: 9,
                      outIndexSlot: 10,
                      preserveNullAndEmptyArrays: 1,
                      inputStage: {
                        stage: "project",
                        planNodeId: 3,
                        nReturned: 3,
                        executionTimeMillisEstimate: 0,
                        opens: 3,
                        closes: 3,
                        saveState: 1,
                        restoreState: 1,
                        isEOF: 1,
                        projections: {
                          "8": "getField(s6, \"n\") "
                        },
                        inputStage: {
                          stage: "limit",
                          planNodeId: 3,
                          nReturned: 3,
                          executionTimeMillisEstimate: 0,
                          opens: 3,
                          closes: 3,
                          saveState: 1,
                          restoreState: 1,
                          isEOF: 1,
                          limit: 1,
                          inputStage: {
                            stage: "coscan",
                            planNodeId: 3,
                            nReturned: 3,
                            executionTimeMillisEstimate: 0,
                            opens: 3,
                            closes: 3,
                            saveState: 1,
                            restoreState: 1,
                            isEOF: 0
                          }
                        }
                      }
                    }
                  }
                }
              },
              innerStage: {
                stage: "limit",
                planNodeId: 3,
                nReturned: 3,
                executionTimeMillisEstimate: 0,
                opens: 3,
                closes: 1,
                saveState: 1,
                restoreState: 1,
                isEOF: 1,
                limit: 1,
                inputStage: {
                  stage: "union",
                  planNodeId: 3,
                  nReturned: 3,
                  executionTimeMillisEstimate: 0,
                  opens: 3,
                  closes: 1,
                  saveState: 1,
                  restoreState: 1,
                  isEOF: 0,
                  inputSlots: [
                    NumberLong("30"),
                    NumberLong("31")
                  ],
                  outputSlots: [
                    NumberLong("32")
                  ],
                  inputStages: [
                    {
                      stage: "project",
                      planNodeId: 3,
                      nReturned: 3,
                      executionTimeMillisEstimate: 0,
                      opens: 3,
                      closes: 3,
                      saveState: 1,
                      restoreState: 1,
                      isEOF: 0,
                      projections: {
                        "30": "getElement(s28, 0) "
                      },
                      inputStage: {
                        stage: "group",
                        planNodeId: 3,
                        nReturned: 3,
                        executionTimeMillisEstimate: 0,
                        opens: 3,
                        closes: 3,
                        saveState: 1,
                        restoreState: 1,
                        isEOF: 0,
                        groupBySlots: [],
                        expressions: {
                          "28": "addToArrayCapped(s26, 104857600) ",
                          initExprs: {
                            "28": null
                          }
                        },
                        mergingExprs: {
                          "29": "aggConcatArraysCapped(s29, 104857600) "
                        },
                        usedDisk: false,
                        spills: 0,
                        spilledBytes: 0,
                        spilledRecords: 0,
                        spilledDataStorageSize: 0,
                        inputStage: {
                          stage: "filter",
                          planNodeId: 3,
                          nReturned: 3,
                          executionTimeMillisEstimate: 0,
                          opens: 3,
                          closes: 3,
                          saveState: 1,
                          restoreState: 1,
                          isEOF: 1,
                          numTested: 3,
                          filter: "traverseF((getField(s26, \"n\") ?: null), lambda(l1.0) { isMember(l1.0, s13) }, true) ",
                          inputStage: {
                            stage: "nlj",
                            planNodeId: 3,
                            nReturned: 3,
                            executionTimeMillisEstimate: 0,
                            opens: 3,
                            closes: 3,
                            saveState: 1,
                            restoreState: 1,
                            isEOF: 1,
                            totalDocsExamined: 3,
                            totalKeysExamined: 3,
                            collectionScans: 0,
                            collectionSeeks: 3,
                            indexScans: 0,
                            indexSeeks: 3,
                            indexesUsed: [
                              "n_1_status_1"
                            ],
                            innerOpens: 3,
                            innerCloses: 3,
                            outerProjects: [],
                            outerCorrelated: [
                              NumberLong("22"),
                              NumberLong("24"),
                              NumberLong("25"),
                              NumberLong("23"),
                              NumberLong("21")
                            ],
                            outerStage: {
                              stage: "nlj",
                              planNodeId: 3,
                              nReturned: 3,
                              executionTimeMillisEstimate: 0,
                              opens: 3,
                              closes: 3,
                              saveState: 1,
                              restoreState: 1,
                              isEOF: 1,
                              totalDocsExamined: 0,
                              totalKeysExamined: 3,
                              collectionScans: 0,
                              collectionSeeks: 0,
                              indexScans: 0,
                              indexSeeks: 3,
                              indexesUsed: [
                                "n_1_status_1"
                              ],
                              innerOpens: 3,
                              innerCloses: 3,
                              outerProjects: [
                                NumberLong("21")
                              ],
                              outerCorrelated: [
                                NumberLong("19"),
                                NumberLong("20")
                              ],
                              outerStage: {
                                stage: "nlj",
                                planNodeId: 3,
                                nReturned: 3,
                                executionTimeMillisEstimate: 0,
                                opens: 3,
                                closes: 3,
                                saveState: 1,
                                restoreState: 1,
                                isEOF: 1,
                                totalDocsExamined: 0,
                                totalKeysExamined: 0,
                                collectionScans: 0,
                                collectionSeeks: 0,
                                indexScans: 0,
                                indexSeeks: 0,
                                indexesUsed: [],
                                innerOpens: 3,
                                innerCloses: 3,
                                outerProjects: [],
                                outerCorrelated: [
                                  NumberLong("14")
                                ],
                                outerStage: {
                                  stage: "unwind",
                                  planNodeId: 3,
                                  nReturned: 3,
                                  executionTimeMillisEstimate: 0,
                                  opens: 3,
                                  closes: 3,
                                  saveState: 1,
                                  restoreState: 1,
                                  isEOF: 1,
                                  inputSlot: 13,
                                  outSlot: 14,
                                  outIndexSlot: 15,
                                  preserveNullAndEmptyArrays: 1,
                                  inputStage: {
                                    stage: "limit",
                                    planNodeId: 3,
                                    nReturned: 3,
                                    executionTimeMillisEstimate: 0,
                                    opens: 3,
                                    closes: 3,
                                    saveState: 1,
                                    restoreState: 1,
                                    isEOF: 1,
                                    limit: 1,
                                    inputStage: {
                                      stage: "coscan",
                                      planNodeId: 3,
                                      nReturned: 3,
                                      executionTimeMillisEstimate: 0,
                                      opens: 3,
                                      closes: 3,
                                      saveState: 1,
                                      restoreState: 1,
                                      isEOF: 0
                                    }
                                  }
                                },
                                innerStage: {
                                  stage: "project",
                                  planNodeId: 3,
                                  nReturned: 3,
                                  executionTimeMillisEstimate: 0,
                                  opens: 3,
                                  closes: 3,
                                  saveState: 1,
                                  restoreState: 1,
                                  isEOF: 1,
                                  projections: {
                                    "19": "ks(1ll, 0, s18, 1ll) ",
                                    "20": "ks(1ll, 0, s18, 2ll) ",
                                    "21": "{\"n\" : 1, \"status\" : 1} "
                                  },
                                  inputStage: {
                                    stage: "union",
                                    planNodeId: 3,
                                    nReturned: 3,
                                    executionTimeMillisEstimate: 0,
                                    opens: 3,
                                    closes: 3,
                                    saveState: 1,
                                    restoreState: 1,
                                    isEOF: 1,
                                    inputSlots: [
                                      NumberLong("16"),
                                      NumberLong("17")
                                    ],
                                    outputSlots: [
                                      NumberLong("18")
                                    ],
                                    inputStages: [
                                      {
                                        stage: "filter",
                                        planNodeId: 3,
                                        nReturned: 0,
                                        executionTimeMillisEstimate: 0,
                                        opens: 3,
                                        closes: 3,
                                        saveState: 1,
                                        restoreState: 1,
                                        isEOF: 1,
                                        numTested: 3,
                                        filter: "(isArray(s14) && !(isMember(s16, s13))) ",
                                        inputStage: {
                                          stage: "project",
                                          planNodeId: 3,
                                          nReturned: 3,
                                          executionTimeMillisEstimate: 0,
                                          opens: 3,
                                          closes: 3,
                                          saveState: 1,
                                          restoreState: 1,
                                          isEOF: 1,
                                          projections: {
                                            "16": "(getElement(s14, 0) ?: undefined) "
                                          },
                                          inputStage: {
                                            stage: "limit",
                                            planNodeId: 3,
                                            nReturned: 3,
                                            executionTimeMillisEstimate: 0,
                                            opens: 3,
                                            closes: 3,
                                            saveState: 1,
                                            restoreState: 1,
                                            isEOF: 1,
                                            limit: 1,
                                            inputStage: {
                                              stage: "coscan",
                                              planNodeId: 3,
                                              nReturned: 3,
                                              executionTimeMillisEstimate: 0,
                                              opens: 3,
                                              closes: 3,
                                              saveState: 1,
                                              restoreState: 1,
                                              isEOF: 0
                                            }
                                          }
                                        }
                                      },
                                      {
                                        stage: "project",
                                        planNodeId: 3,
                                        nReturned: 3,
                                        executionTimeMillisEstimate: 0,
                                        opens: 3,
                                        closes: 3,
                                        saveState: 1,
                                        restoreState: 1,
                                        isEOF: 1,
                                        projections: {
                                          "17": "s14 "
                                        },
                                        inputStage: {
                                          stage: "limit",
                                          planNodeId: 3,
                                          nReturned: 3,
                                          executionTimeMillisEstimate: 0,
                                          opens: 3,
                                          closes: 3,
                                          saveState: 1,
                                          restoreState: 1,
                                          isEOF: 1,
                                          limit: 1,
                                          inputStage: {
                                            stage: "coscan",
                                            planNodeId: 3,
                                            nReturned: 3,
                                            executionTimeMillisEstimate: 0,
                                            opens: 3,
                                            closes: 3,
                                            saveState: 1,
                                            restoreState: 1,
                                            isEOF: 0
                                          }
                                        }
                                      }
                                    ]
                                  }
                                }
                              },
                              innerStage: {
                                stage: "ixseek",
                                planNodeId: 3,
                                nReturned: 3,
                                executionTimeMillisEstimate: 0,
                                opens: 3,
                                closes: 3,
                                saveState: 1,
                                restoreState: 1,
                                isEOF: 1,
                                indexName: "n_1_status_1",
                                keysExamined: 3,
                                seeks: 3,
                                numReads: 6,
                                indexKeySlot: 23,
                                recordIdSlot: 22,
                                snapshotIdSlot: 24,
                                indexIdentSlot: 25,
                                outputSlots: [],
                                indexKeysToInclude: "00000000000000000000000000000000",
                                seekKeyLow: "s19 ",
                                seekKeyHigh: "s20 "
                              }
                            },
                            innerStage: {
                              stage: "limit",
                              planNodeId: 3,
                              nReturned: 3,
                              executionTimeMillisEstimate: 0,
                              opens: 3,
                              closes: 3,
                              saveState: 1,
                              restoreState: 1,
                              isEOF: 1,
                              limit: 1,
                              inputStage: {
                                stage: "seek",
                                planNodeId: 3,
                                nReturned: 3,
                                executionTimeMillisEstimate: 0,
                                opens: 3,
                                closes: 3,
                                saveState: 1,
                                restoreState: 1,
                                isEOF: 0,
                                numReads: 3,
                                recordSlot: 26,
                                recordIdSlot: 27,
                                seekRecordIdSlot: 22,
                                snapshotIdSlot: 24,
                                indexIdentSlot: 25,
                                indexKeySlot: 23,
                                indexKeyPatternSlot: 21,
                                scanFieldNames: [],
                                scanFieldSlots: []
                              }
                            }
                          }
                        }
                      }
                    },
                    {
                      stage: "project",
                      planNodeId: 3,
                      nReturned: 0,
                      executionTimeMillisEstimate: 0,
                      opens: 0,
                      closes: 0,
                      saveState: 1,
                      restoreState: 1,
                      isEOF: 0,
                      projections: {
                        "31": "[] "
                      },
                      inputStage: {
                        stage: "limit",
                        planNodeId: 3,
                        nReturned: 0,
                        executionTimeMillisEstimate: 0,
                        opens: 0,
                        closes: 0,
                        saveState: 1,
                        restoreState: 1,
                        isEOF: 0,
                        inputStage: {
                          stage: "coscan",
                          planNodeId: 3,
                          nReturned: 0,
                          executionTimeMillisEstimate: 0,
                          opens: 0,
                          closes: 0,
                          saveState: 1,
                          restoreState: 1,
                          isEOF: 0
                        }
                      }
                    }
                  ]
                }
              }
            }
          }
        }
      },
      nReturned: NumberLong("3"),
      executionTimeMillisEstimate: NumberLong("0")
    },
    {
      $addFields: {
        k: {
          $const: 1
        }
      },
      nReturned: NumberLong("3"),
      executionTimeMillisEstimate: NumberLong("0")
    }
  ],
  queryShapeHash: "BC05CF916C0E14A9AD5EAC53CC37CD2B736299E1845244B3A9068E81D1CB185B",
  serverInfo: {
    host: "localhost",
    port: 0,
    version: "8.0.32",
    gitVersion: "f9eb55a7cc900f33a722a5b32a0fdbf54385c749"
  },
  serverParameters: {
    internalQueryFacetBufferSizeBytes: 104857600,
    internalQueryFacetMaxOutputDocSizeBytes: 104857600,
    internalLookupStageIntermediateDocumentMaxSizeBytes: 104857600,
    internalDocumentSourceGroupMaxMemoryBytes: 104857600,
    internalQueryMaxBlockingSortMemoryUsageBytes: 104857600,
    internalQueryProhibitBlockingMergeOnMongoS: 0,
    internalQueryMaxAddToSetBytes: 104857600,
    internalDocumentSourceSetWindowFieldsMaxMemoryBytes: 104857600,
    internalQueryFrameworkControl: "trySbeRestricted",
    internalQueryPlannerIgnoreIndexWithCollationForRegex: 1
  },
  command: {
    aggregate: "orders",
    pipeline: [
      {
        $match: {
          n: {
            $lt: 3
          }
        }
      },
      {
        $lookup: {
          from: "orders",
          localField: "n",
          foreignField: "n",
          as: "x"
        }
      },
      {
        $addFields: {
          k: 1
        }
      }
    ],
    cursor: {},
    allowDiskUse: false,
    $db: "test_249B498365534BDFBEC6"
  },
  ok: Double(1),
  $clusterTime: {
    clusterTime: Timestamp({ t: 1790618067, i: 24 }),
    signature: {
      hash: BinData(0, "AAAAAAAAAAAAAAAAAAAAAAAAAAA="),
      keyId: NumberLong("0")
    }
  },
  operationTime: Timestamp({ t: 1790618067, i: 24 })
}
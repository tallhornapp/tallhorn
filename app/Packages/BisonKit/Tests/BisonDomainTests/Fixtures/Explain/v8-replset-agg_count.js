{
  explainVersion: "2",
  stages: [
    {
      $cursor: {
        queryPlanner: {
          namespace: "test_249B498365534BDFBEC6.orders",
          parsedQuery: {},
          indexFilterSet: false,
          queryHash: "B3956D95",
          planCacheShapeHash: "B3956D95",
          planCacheKey: "E66D7B71",
          optimizationTimeMillis: 0,
          maxIndexedOrSolutionsReached: false,
          maxIndexedAndSolutionsReached: false,
          maxScansToExplodeReached: false,
          prunedSimilarIndexes: false,
          winningPlan: {
            isCached: false,
            queryPlan: {
              stage: "GROUP",
              planNodeId: 2,
              inputStage: {
                stage: "COLLSCAN",
                planNodeId: 1,
                filter: {},
                direction: "forward"
              }
            },
            slotBasedPlan: {
              slots: "$$RESULT=s7 env: {  }",
              stages: "[2] project [s7 = newObj(\"_id\", s5, \"c\", s6)] \n[2] project [s5 = null, s6 = (convert ( s4, int32) ?: s4)] \n[2] group [] [s4 = count()] spillSlots[s3] mergingExprs[sum(s3)] \n[1] scan s1 s2 none none none none none none lowPriority [] @\"6c696d60-8afb-4fcf-bfa2-db164b556df3\" true false "
            }
          },
          rejectedPlans: []
        },
        executionStats: {
          executionSuccess: true,
          nReturned: 1,
          executionTimeMillis: 0,
          totalKeysExamined: 0,
          totalDocsExamined: 1000,
          executionStages: {
            stage: "project",
            planNodeId: 2,
            nReturned: 1,
            executionTimeMillisEstimate: 0,
            opens: 1,
            closes: 1,
            saveState: 1,
            restoreState: 1,
            isEOF: 1,
            projections: {
              "7": "newObj(\"_id\", s5, \"c\", s6) "
            },
            inputStage: {
              stage: "project",
              planNodeId: 2,
              nReturned: 1,
              executionTimeMillisEstimate: 0,
              opens: 1,
              closes: 1,
              saveState: 1,
              restoreState: 1,
              isEOF: 1,
              projections: {
                "5": "null ",
                "6": "(convert ( s4, int32) ?: s4) "
              },
              inputStage: {
                stage: "group",
                planNodeId: 2,
                nReturned: 1,
                executionTimeMillisEstimate: 0,
                opens: 1,
                closes: 1,
                saveState: 1,
                restoreState: 1,
                isEOF: 1,
                groupBySlots: [],
                expressions: {
                  "4": "count() ",
                  initExprs: {
                    "4": null
                  }
                },
                mergingExprs: {
                  "3": "sum(s3) "
                },
                usedDisk: false,
                spills: 0,
                spilledBytes: 0,
                spilledRecords: 0,
                spilledDataStorageSize: 0,
                inputStage: {
                  stage: "scan",
                  planNodeId: 1,
                  nReturned: 1000,
                  executionTimeMillisEstimate: 0,
                  opens: 1,
                  closes: 1,
                  saveState: 1,
                  restoreState: 1,
                  isEOF: 1,
                  numReads: 1000,
                  recordSlot: 1,
                  recordIdSlot: 2,
                  scanFieldNames: [],
                  scanFieldSlots: []
                }
              }
            }
          }
        }
      },
      nReturned: NumberLong("1"),
      executionTimeMillisEstimate: NumberLong("1")
    },
    {
      $project: {
        c: true,
        _id: false
      },
      nReturned: NumberLong("1"),
      executionTimeMillisEstimate: NumberLong("1")
    }
  ],
  queryShapeHash: "2C827904F935FB8BD2CCB9138CABF21C3DE4B9EF44F5AADBFE8765477CABB580",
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
        $count: "c"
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
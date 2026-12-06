import os
import shutil
import re
import time
from watchdog.observers import Observer
from database import DatabaseOperations
from filehandler import FileHandler

if __name__ == "__main__":

    # directories = {
    #     "H6K1-porta_be": "K:/10.180.80.13/",
    #     "H6K1-teher_be": "K:/10.180.80.24/",
    #     "H6K1-porta_ki": "K:/10.180.80.25/",
    #     "H6K1-main": "K:/"
    # }

    directories = {
        "H6K1-porta_be": r"\\10.180.80.102\\kamera\\10.180.80.13\\",
        "H6K1-teher_be": r"\\10.180.80.102\\kamera\\10.180.80.24\\",
        "H6K1-porta_ki": r"\\10.180.80.102\\kamera\\10.180.80.25\\",
        "H6K1-main": r"\\10.180.80.102\\kamera\\"
    }

    success_dir = "K:/success/"
    failed_dir = "K:/failed/"
    no_plate_dir = "K:/no_plate/"
    processed_files = set()

    observers = []

    for ip, directory in directories.items():
        event_handler = FileHandler(directory, success_dir, failed_dir, no_plate_dir, processed_files, ip)
        observer = Observer()
        observer.schedule(event_handler, path=directory, recursive=False)
        observer.start()
        observers.append(observer)
        print(f"Observer megy! Figyelt mappák: {directory}")

    try:
        while True:
            time.sleep(1)
            pass
    except KeyboardInterrupt:
        observer.stop()
    observer.join()
